#!/usr/bin/env bash
# Complete resource snapshot of a Netris lab. Writes a directory of TSV/text files so
# nothing is missed by a hand-picked list: every namespace, every operator (CSV),
# every image, every PVC, every domain.
#
#   bash scripts/resource-snapshot.sh <label> [output-dir]
#   -> <output-dir>/resource-snapshot-<label>/   (default: $PWD)
set -uo pipefail
label="${1:-current}"
out="${2:-$PWD}/resource-snapshot-${label}"
# A caller that selected a cluster keeps it; only default to the lab's own kubeconfig.
export KUBECONFIG="${KUBECONFIG:-/root/.kube/config}"
failed=0
node="$(oc get nodes -o jsonpath='{.items[0].metadata.name}')" || failed=1
mkdir -p "$out"

echo "snapshot '$label' of node $node at $(date -Is) -> $out"

# --- domains: configured and resident, plus disks
{
  for d in $(virsh list --all --name | grep -v '^$'); do
    cpu=$(virsh dominfo "$d" | awk -F: '/CPU\(s\)/{gsub(/ /,"",$2); print $2}')
    mem=$(virsh dominfo "$d" | awk -F: '/Max memory/{gsub(/ /,"",$2); print int($2/1024)}')
    rss=$(virsh dommemstat "$d" 2>/dev/null | awk '/^rss/{print int($2/1024)}')
    printf '%s\t%s\t%s\t%s\t%s\n' "$d" "${cpu:-0}" "${mem:-0}" "${rss:-0}" "$(virsh domstate "$d" 2>/dev/null)"
  done
} > "$out/domains.tsv"
{
  for d in $(virsh list --all --name | grep -v '^$'); do
    echo "== $d"
    virsh domblklist "$d" --details 2>/dev/null | awk 'NR>2{print "  "$0}'
  done
} > "$out/domain-disks.txt"

# --- namespaces: every one, requests and actual
rm -f "$out/namespaces.tsv"  # never leave a previous run's table beside a failed capture
oc get pods -A -o json > "$out/pods.json" 2>/dev/null || failed=1
oc adm top pods -A --no-headers > "$out/top-pods.txt" 2>/dev/null || failed=1
python3 - "$out" <<'PY' || failed=1
import json, sys, collections
out = sys.argv[1]
d = json.load(open(f"{out}/pods.json"))

def cpu_m(v):
    v = str(v or "0")
    return int(float(v[:-1])) if v.endswith("m") else int(float(v) * 1000) if v else 0

# Bytes per suffix: k8s accepts both binary (Mi) and decimal (M) quantities.
_UNITS = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40,
          "k": 10**3, "K": 10**3, "M": 10**6, "G": 10**9, "T": 10**12}

def mem_mi(v):
    v = str(v or "0")
    for suffix in ("Ki", "Mi", "Gi", "Ti"):
        if v.endswith(suffix):
            return int(float(v[:-2]) * _UNITS[suffix] / 2**20)
    if v and v[-1] in "kKMGTPE":
        return int(float(v[:-1]) * _UNITS.get(v[-1], 10**15) / 2**20)
    return int(float(v) / 2**20) if v else 0

req = collections.defaultdict(lambda: [0, 0, 0])
for p in d["items"]:
    ns = p["metadata"]["namespace"]
    req[ns][2] += 1
    if p["status"].get("phase") not in ("Running", "Pending"):
        continue
    for c in p["spec"].get("containers", []):
        r = c.get("resources", {}).get("requests", {})
        req[ns][0] += cpu_m(r.get("cpu"))
        req[ns][1] += mem_mi(r.get("memory"))

use = collections.defaultdict(lambda: [0, 0])
for line in open(f"{out}/top-pods.txt"):
    parts = line.split()
    if len(parts) < 4:
        continue
    ns, _, cpu, mem = parts[0], parts[1], parts[2], parts[3]
    use[ns][0] += cpu_m(cpu)
    use[ns][1] += mem_mi(mem)

with open(f"{out}/namespaces.tsv", "w") as f:
    f.write("namespace\tpods\tcpu_req_m\tmem_req_mi\tcpu_use_m\tmem_use_mi\n")
    for ns in sorted(set(req) | set(use)):
        r = req.get(ns, [0, 0, 0]); u = use.get(ns, [0, 0])
        f.write(f"{ns}\t{r[2]}\t{r[0]}\t{r[1]}\t{u[0]}\t{u[1]}\n")
PY

# --- what is actually installed (authoritative operator list)
oc get csv -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,PHASE:.status.phase,VERSION:.spec.version --no-headers > "$out/csvs.tsv" 2>/dev/null
oc get subscriptions -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,PKG:.spec.name,CHANNEL:.spec.channel --no-headers > "$out/subscriptions.tsv" 2>/dev/null
oc get catalogsources -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,TYPE:.spec.sourceType --no-headers > "$out/catalogsources.tsv" 2>/dev/null

# --- storage: every PVC, the node's filesystems, container store, LVMS
oc get pvc -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,SC:.spec.storageClassName,SIZE:.spec.resources.requests.storage,STATUS:.status.phase --no-headers > "$out/pvcs.tsv" 2>/dev/null
oc get sc -o custom-columns=NAME:.metadata.name,PROVISIONER:.provisioner,MODE:.volumeBindingMode --no-headers > "$out/storageclasses.tsv" 2>/dev/null
oc describe node "$node" > "$out/node-describe.txt" 2>/dev/null
oc debug "node/$node" -t=false -- chroot /host sh -c 'df -h / /var /var/lib/containers 2>/dev/null; echo ---; du -sh /var/lib/containers/storage /var/lib/containers/storage/overlay 2>/dev/null; echo ---; vgs 2>/dev/null; echo ---; pvs 2>/dev/null' > "$out/node-storage.txt" 2>&1

# --- images, with sizes, grouped so duplicates are visible
rm -f "$out/images.tsv" "$out/images-by-repo.tsv"
oc debug "node/$node" -t=false -- chroot /host crictl images -o json > "$out/images.json" 2>/dev/null || failed=1
python3 - "$out" <<'PY' || failed=1
import json, sys, collections
out = sys.argv[1]
d = json.load(open(f"{out}/images.json"))
imgs = d.get("images") or []
with open(f"{out}/images.tsv", "w") as f:
    f.write("size_gib\trepo\ttag\tdigest\n")
    for i in sorted(imgs, key=lambda x: -int(x.get("size", 0))):
        size = int(i.get("size", 0)) / 2**30
        tags = i.get("repoTags") or ["<none>"]
        for t in tags:
            repo, _, tag = t.rpartition(":")
            f.write(f"{size:.2f}\t{repo}\t{tag}\t{i.get('id','')[:19]}\n")
by_repo = collections.Counter()
for i in imgs:
    size = int(i.get("size", 0)) / 2**30
    tags = i.get("repoTags") or ["<none>"]
    repo = tags[0].rpartition(":")[0]
    by_repo[repo] += size
with open(f"{out}/images-by-repo.tsv", "w") as f:
    f.write("size_gib\tcount\trepo\n")
    counts = collections.Counter()
    for i in imgs:
        tags = i.get("repoTags") or ["<none>"]
        counts[tags[0].rpartition(":")[0]] += 1
    for repo, size in by_repo.most_common():
        f.write(f"{size:.2f}\t{counts[repo]}\t{repo}\n")
print(f"images: {len(imgs)}, {sum(int(i.get('size',0)) for i in imgs)/2**30:.0f} GiB")
PY

# --- host pool
du -sh /var/lib/libvirt/images/* 2>/dev/null | sort -h > "$out/host-images-du.txt"
if [ "$failed" -ne 0 ]; then
  echo "INCOMPLETE: a required collection step failed above; '$out' is a partial snapshot" >&2
  exit 1
fi
echo "done: $out"
