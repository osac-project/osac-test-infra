package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/netrisai/netriswebapi/v2/types/ipam"
	"github.com/pulumi/pulumi-libvirt/sdk/go/libvirt"
	"github.com/pulumi/pulumi/sdk/v3/go/common/resource"
	"github.com/pulumi/pulumi/sdk/v3/go/pulumi"
	"gopkg.in/yaml.v3"
)

func sgCloudInitArgs() map[string]interface{} {
	return map[string]interface{}{
		"hostname":          "softgate",
		"passwordHash":      "hash",
		"sshAuthKey":        []string{"key"},
		"installedPackages": []string{"lldpd"},
		"dnsServer":         "10.0.0.1",
		"ctlInfo": NetrisControllerInfo{
			Version: "4.16.0-001",
			AuthKey: "auth-key",
			AptRepo: "main",
		},
		"allVms": [][]map[string]string{{
			{
				"Type":        "softgate",
				"Name":        "ns-softgate-0",
				"MainAddress": "10.2.3.1",
				"MgmtAddress": "10.3.3.1/24",
			},
		}},
	}
}

// userData parses rendered cloud-init user data and returns its runcmd entries.
func userData(t *testing.T, cloudInit string) []interface{} {
	t.Helper()
	var doc map[string]interface{}
	if err := yaml.Unmarshal([]byte(cloudInit), &doc); err != nil {
		t.Fatalf("rendered cloud-init is not valid YAML: %v", err)
	}
	runcmd, ok := doc["runcmd"].([]interface{})
	if !ok {
		t.Fatalf("rendered cloud-init has no runcmd list")
	}
	return runcmd
}

func TestSoftgateCloudInitDownloadsInstallerBeforeRunningIt(t *testing.T) {
	cloudInit := prepareCloudInitSG(sgCloudInitArgs(), false)
	userData(t, cloudInit)

	if strings.Contains(cloudInit, "get.netris.io | sh") {
		t.Fatal("the Netris installer must not be piped into sh: a failed download then runs nothing, silently")
	}
	download := strings.Index(cloudInit, "-o /root/netris-install.sh https://get.netris.io")
	run := strings.Index(cloudInit, "sh /root/netris-install.sh --lo $MAINIP")
	if download < 0 || run < 0 || run < download {
		t.Fatal("softgate cloud-init must download the installer to a file, then run it")
	}
	if !strings.Contains(cloudInit[download-400:download], "curl -fsSL --retry 12") {
		t.Fatal("the installer download must fail on HTTP errors and retry")
	}
	if !strings.Contains(cloudInit, `echo "netris-download: FAILED https://get.netris.io" >&2`) {
		t.Fatal("a failed installer download must be logged")
	}
}

// shellify joins runcmd entries into one /bin/sh script the way cloud-init does
// (cloudinit.util.shellify): a string entry is copied as is, a list entry is
// shell-quoted and joined. An exit in any entry therefore ends all of runcmd.
func shellify(runcmd []interface{}) string {
	var b strings.Builder
	b.WriteString("#!/bin/sh\n")
	for _, entry := range runcmd {
		switch v := entry.(type) {
		case string:
			b.WriteString(v + "\n")
		case []interface{}:
			parts := make([]string, 0, len(v))
			for _, p := range v {
				parts = append(parts, "'"+strings.ReplaceAll(p.(string), "'", `'"'"'`)+"'")
			}
			b.WriteString(strings.Join(parts, " ") + "\n")
		}
	}
	return b.String()
}

// runMgmtRuncmd runs the mgmt-server runcmd as cloud-init would, with every
// system path moved under a temp dir and every external command stubbed: the
// stubs append their argv to calls.log; curl writes its -o file, or fails for
// curlFails. dpkg-query reports every package installed except those in missing,
// until apt-get has run once; a missing entry "name=status" reports that status
// (a partial install) and a plain name reports the package as unknown. It returns the script's exit code, its output and calls.log.
func runMgmtRuncmd(t *testing.T, curlFails bool, missing ...string) (int, string, string, string) {
	t.Helper()
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("sh not available")
	}
	args := sgCloudInitArgs()
	args["hostname"] = "mgmt-server"
	args["installedPackages"] = mgmtPackages
	subnet := ipam.IPAM{DefaultGateway: "192.168.122.10", Prefix: "192.168.122.0/24"}
	subnet.Subnet.Length = 24
	args["ips"] = []ipam.IPAM{subnet}
	script := shellify(userData(t, prepareCloudInitForMgmt(args, false)))

	root := t.TempDir()
	for _, dir := range []string{"etc/iptables", "etc/dhcp", "root", "tmp", "var/www/html", "bin"} {
		if err := os.MkdirAll(filepath.Join(root, dir), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// One pass, so a path already moved under root (itself under /tmp/) is not
	// rewritten again by the /tmp/ rule.
	var pairs []string
	for _, prefix := range []string{"/etc/", "/root/", "/tmp/", "/var/"} {
		for _, before := range []string{" ", "<", ">", "\""} {
			pairs = append(pairs, before+prefix, before+root+prefix)
		}
	}
	script = strings.NewReplacer(pairs...).Replace(script)
	curl := `out=""; prev=""; for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done`
	if curlFails {
		curl += "\nexit 22"
	} else {
		curl += "\n" + `[ -n "$out" ] || exit 2; echo stub > "$out" || exit 23; echo "stub http=200"`
	}
	installed := filepath.Join(root, "apt-installed")
	dpkg := `[ -f "` + installed + `" ] && { printf 'install ok installed'; exit 0; }`
	for _, p := range missing {
		if name, status, partial := strings.Cut(p, "="); partial {
			dpkg += "\n" + `[ "$3" = "` + name + `" ] && { printf '` + status + `'; exit 0; }`
		} else {
			dpkg += "\n" + `[ "$3" = "` + p + `" ] && exit 1`
		}
	}
	stubs := map[string]string{
		"curl": curl, "systemctl": "", "sysctl": "", "iptables-restore": "",
		"apt-get": `touch "` + installed + `"`, "dpkg-query": dpkg + "\nprintf 'install ok installed'", "sleep": "", "sudo": `"$@"`,
	}
	calls := filepath.Join(root, "calls.log")
	for name, body := range stubs {
		content := "#!/bin/sh\necho \"" + name + " $*\" >> " + calls + "\n" + body + "\n"
		if err := os.WriteFile(filepath.Join(root, "bin", name), []byte(content), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	scriptPath := filepath.Join(root, "runcmd")
	if err := os.WriteFile(scriptPath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, "sh", scriptPath)
	cmd.Env = append(os.Environ(), "PATH="+filepath.Join(root, "bin")+":"+os.Getenv("PATH"))
	out, err := cmd.CombinedOutput()
	code := 0
	if exitErr, ok := err.(*exec.ExitError); ok {
		code = exitErr.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	log, err := os.ReadFile(calls)
	if err != nil {
		t.Fatalf("reading the stub call log: %v\noutput:\n%s", err, out)
	}
	return code, string(out), string(log), root
}

func TestMgmtServerRoutesTheControllerAddressToTheLabHost(t *testing.T) {
	args := sgCloudInitArgs()
	args["mtu"] = "9000"
	args["labHostIP"] = "192.168.16.254"
	subnet := ipam.IPAM{DefaultGateway: "192.168.16.1", Prefix: "192.168.16.0/20"}
	subnet.Subnet.Length = 20
	args["ips"] = []ipam.IPAM{subnet}
	var network struct {
		Ethernets map[string]struct {
			Addresses []string
			Routes    []struct{ To, Via string }
		}
	}
	if err := yaml.Unmarshal([]byte(prepareCloudInitForMgmt(args, true)), &network); err != nil {
		t.Fatal(err)
	}
	ens4 := network.Ethernets["ens4"]
	if len(ens4.Addresses) != 1 || ens4.Addresses[0] != "192.168.16.1/20" {
		t.Fatalf("ens4 must hold the gateway of each management subnet, got %v", ens4.Addresses)
	}
	if len(ens4.Routes) != 1 || ens4.Routes[0].To != controllerIP+"/32" || ens4.Routes[0].Via != "192.168.16.254" {
		t.Fatalf("switches and softgates reach the controller through the lab host, got routes %v", ens4.Routes)
	}
}

func TestMgmtRuncmdNeedsNoDownloads(t *testing.T) {
	code, out, calls, root := runMgmtRuncmd(t, true)
	if code != 0 {
		t.Fatalf("runcmd must not depend on a download (exit %d)\noutput:\n%s", code, out)
	}
	if strings.Contains(calls, "curl ") {
		t.Fatalf("runcmd must not download anything, calls:\n%s", calls)
	}
	if !strings.Contains(calls, "systemctl disable unattended-upgrades") {
		t.Fatalf("runcmd must reach its last entry, calls:\n%s", calls)
	}
	// It forwards between hosts of one link; a redirect would teach them a path the
	// other side does not route back.
	conf, err := os.ReadFile(filepath.Join(root, "etc", "sysctl.conf"))
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"net.ipv4.ip_forward=1", "net.ipv4.conf.all.send_redirects=0", "net.ipv4.conf.ens4.send_redirects=0"} {
		if !strings.Contains(string(conf), want+"\n") {
			t.Errorf("sysctl.conf lacks %s:\n%s", want, conf)
		}
	}
}

func TestSortLinkMappingsByNumericLocalPort(t *testing.T) {
	links := []LinkMapping{
		{LocalPortIndex: 10, Local: "eth10"},
		{LocalPortIndex: 9, Local: "eth9"},
		{LocalPortIndex: 11, Local: "eth11"},
	}

	sortLinkMappings(links)

	got := []string{links[0].Local, links[1].Local, links[2].Local}
	want := []string{"eth9", "eth10", "eth11"}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("link order = %v, want %v", got, want)
		}
	}
}

func TestControllerInfoUsesConfiguredBackendVersion(t *testing.T) {
	info := controllerInfo(
		NetrisController{BackendVersion: "4.16.0-008"},
		"auth-key",
		"main",
	)

	if info.Version != "4.16.0-008" {
		t.Fatalf("expected configured backend version 4.16.0-008, got %q", info.Version)
	}
}

func TestPrepareCloudInitSGGuardsNetworkScriptInBootcmd(t *testing.T) {
	cloudInit := prepareCloudInitSG(map[string]interface{}{
		"hostname":          "softgate",
		"passwordHash":      "hash",
		"sshAuthKey":        []string{"key"},
		"installedPackages": []string{"lldpd"},
		"dnsServer":         "10.0.0.1",
		"ctlInfo": NetrisControllerInfo{
			Version: "4.16.0-001",
			AuthKey: "auth-key",
			AptRepo: "main",
		},
		"allVms": [][]map[string]string{{
			{
				"Type":        "softgate",
				"Name":        "ns-softgate-0",
				"MainAddress": "10.2.3.1",
				"MgmtAddress": "10.3.3.1/24",
			},
		}},
	}, false)

	bootcmdStart := strings.Index(cloudInit, "bootcmd:")
	runcmdStart := -1
	writeFilesStart := -1
	if bootcmdStart >= 0 {
		runcmdStart = strings.Index(cloudInit[bootcmdStart:], "runcmd:")
		if runcmdStart >= 0 {
			runcmdStart += bootcmdStart
		}
		writeFilesStart = strings.Index(cloudInit[bootcmdStart:], "write_files:")
		if writeFilesStart >= 0 {
			writeFilesStart += bootcmdStart
		}
	}
	if bootcmdStart < 0 || runcmdStart < 0 || writeFilesStart < 0 || runcmdStart >= writeFilesStart {
		t.Fatalf("cloud-init is missing the expected bootcmd/runcmd/write_files sections")
	}

	bootcmd := cloudInit[bootcmdStart:runcmdStart]
	if !strings.Contains(bootcmd, "if [ -x /etc/network_nics_up.sh ]; then bash /etc/network_nics_up.sh; fi") {
		t.Fatal("softgate bootcmd must run network_nics_up.sh only when the helper exists")
	}

	if count := strings.Count(cloudInit[runcmdStart:writeFilesStart], "bash /etc/network_nics_up.sh"); count != 1 {
		t.Fatalf("network_nics_up.sh invocation count = %d, want 1", count)
	}
}

const testAptMirror = "http://us-east-1.ec2.archive.ubuntu.com/ubuntu"

// ubuntuCloudInits renders every Ubuntu VM's user data with the given aptMirror
// ("" leaves it unset, as when the Pulumi config has no apt_mirror).
func ubuntuCloudInits(t *testing.T, aptMirror string) map[string]string {
	t.Helper()
	args := func() map[string]interface{} {
		a := sgCloudInitArgs()
		if aptMirror != "" {
			a["aptMirror"] = aptMirror
		}
		return a
	}
	mgmt := args()
	mgmt["installedPackages"] = mgmtPackages
	subnet := ipam.IPAM{DefaultGateway: "192.168.122.10", Prefix: "192.168.122.0/24"}
	subnet.Subnet.Length = 24
	mgmt["ips"] = []ipam.IPAM{subnet}
	return map[string]string{
		"server":       prepareCloudInit(args(), false),
		"softgate":     prepareCloudInitSG(args(), false),
		"isp":          prepareCloudInitISP(args(), false),
		"isp-internal": prepareCloudInitISPInternal(args(), false),
		"mgmt-server":  prepareCloudInitForMgmt(mgmt, false),
	}
}

func aptSection(t *testing.T, name, cloudInit string) map[string]interface{} {
	t.Helper()
	var doc map[string]interface{}
	if err := yaml.Unmarshal([]byte(cloudInit), &doc); err != nil {
		t.Fatalf("%s: rendered cloud-init is not valid YAML: %v", name, err)
	}
	apt, ok := doc["apt"].(map[string]interface{})
	if !ok {
		t.Fatalf("%s: cloud-init has no apt section", name)
	}
	return apt
}

func TestUbuntuCloudInitsMakeAptRetryAndTimeOut(t *testing.T) {
	for name, cloudInit := range ubuntuCloudInits(t, "") {
		apt := aptSection(t, name, cloudInit)
		conf, _ := apt["conf"].(string)
		for _, want := range []string{`Acquire::Retries "1";`, `Acquire::http::Timeout "30";`, `Acquire::https::Timeout "30";`} {
			if !strings.Contains(conf, want) {
				t.Errorf("%s: apt conf must contain %s, got:\n%s", name, want, conf)
			}
		}
	}
}

// writtenFiles returns the content of every write_files entry, by path.
func writtenFiles(t *testing.T, name, cloudInit string) map[string]string {
	t.Helper()
	var doc struct {
		WriteFiles []struct {
			Path    string `yaml:"path"`
			Content string `yaml:"content"`
		} `yaml:"write_files"`
	}
	if err := yaml.Unmarshal([]byte(cloudInit), &doc); err != nil {
		t.Fatalf("%s: rendered cloud-init is not valid YAML: %v", name, err)
	}
	files := map[string]string{}
	for _, f := range doc.WriteFiles {
		files[f.Path] = f.Content
	}
	return files
}

// publicMirrors are the full Ubuntu mirrors tried after the configured and the
// Ubuntu mirror; each carries both the main archive and the security pocket.
const publicMirrors = "http://mirrors.edge.kernel.org/ubuntu\tpriority:3\n" +
	"http://ubuntu.mirror.constant.com\tpriority:3\n" +
	"http://mirrors.mit.edu/ubuntu\tpriority:3\n" +
	"http://mirrors.ocf.berkeley.edu/ubuntu\tpriority:3\n" +
	"http://mirror.us.leaseweb.net/ubuntu\tpriority:3\n"

// apt reads each pocket through a mirror list: the configured mirror first, then
// the Ubuntu mirror, then public mirrors, so a file one mirror fails to serve
// (some EC2 mirror hosts stopped answering) is fetched from the next.
// apt-transport-mirror(1): metadata follows the URI after a tab, and the lowest
// priority is tried first.
func TestUbuntuCloudInitsFallBackThroughTheMirrorLists(t *testing.T) {
	for mirror, first := range map[string]string{
		testAptMirror: testAptMirror + "\tpriority:1\n",
		"":            "",
	} {
		for name, cloudInit := range ubuntuCloudInits(t, mirror) {
			apt := aptSection(t, name, cloudInit)
			files := writtenFiles(t, name, cloudInit)
			for pocket, ubuntu := range map[string]string{
				"primary":  "http://archive.ubuntu.com/ubuntu",
				"security": "http://security.ubuntu.com/ubuntu",
			} {
				list := "/etc/apt/osac-mirrors/" + pocket + ".list"
				entries, _ := apt[pocket].([]interface{})
				if len(entries) != 1 {
					t.Fatalf("%s (mirror %q): apt %s must have one entry, got %v", name, mirror, pocket, apt[pocket])
				}
				if uri := entries[0].(map[string]interface{})["uri"]; uri != "mirror+file:"+list {
					t.Errorf("%s (mirror %q): apt %s uri = %v, want mirror+file:%s", name, mirror, pocket, uri, list)
				}
				want := first + ubuntu + "\tpriority:2\n" + publicMirrors
				if got := files[list]; got != want {
					t.Errorf("%s (mirror %q): %s = %q, want %q", name, mirror, list, got, want)
				}
			}
		}
	}
}

func TestSoftgateWaitsForTheMirrorNameBeforeTheFirstAptUpdate(t *testing.T) {
	for mirror, host := range map[string]string{
		"":                                   "archive.ubuntu.com",
		testAptMirror:                        "us-east-1.ec2.archive.ubuntu.com",
		"http://mirror.internal:8080/ubuntu": "mirror.internal",
		"http://192.168.122.20/ubuntu":       "192.168.122.20",
	} {
		args := sgCloudInitArgs()
		if mirror != "" {
			args["aptMirror"] = mirror
		}
		script := shellify(userData(t, prepareCloudInitSG(args, false)))
		wait := strings.Index(script, "apt_host="+host+"\n")
		resolve := strings.Index(script, `until getent hosts "$apt_host"`)
		update := strings.Index(script, "apt-get update")
		if wait < 0 || resolve < wait || update < resolve {
			t.Fatalf("mirror %q: softgate runcmd must wait for %s to resolve before apt-get update (wait=%d resolve=%d update=%d)", mirror, host, wait, resolve, update)
		}
		// getent, not nslookup: nslookup does a reverse (PTR) lookup for an IP
		// mirror, and the wait would never end where that record is missing.
		if !strings.Contains(script, "getent hosts "+host+" > /dev/null") || strings.Contains(script, "nslookup") {
			t.Errorf("mirror %q: the softgate connectivity wait must look up %s with getent", mirror, host)
		}
		if !strings.Contains(script, "apt-get update && apt-get install -y isc-dhcp-client && break") {
			t.Fatal("the isc-dhcp-client install must be retried")
		}
	}
}

func TestMgmtRuncmdReinstallsPackagesCloudInitFailedToInstall(t *testing.T) {
	code, out, calls, _ := runMgmtRuncmd(t, false, "apache2")
	if !strings.Contains(out, "apt-retry: installing missing packages: apache2 (try 1)") {
		t.Fatalf("a missing package must be named and reinstalled (exit %d), output:\n%s", code, out)
	}
	if strings.Contains(out, "(try 2)") {
		t.Fatalf("the retry must stop once the packages are installed, output:\n%s", out)
	}
	install := strings.Index(calls, "apt-get install -y apache2")
	restart := strings.Index(calls, "systemctl restart isc-dhcp-server")
	if install < 0 || restart < install {
		t.Fatalf("missing packages must be installed before the services they provide are used, calls:\n%s", calls)
	}
	if !strings.Contains(calls, "systemctl disable unattended-upgrades") {
		t.Fatalf("runcmd must still reach its last entry, calls:\n%s", calls)
	}
}

func TestMgmtRuncmdReinstallsPartlyInstalledPackages(t *testing.T) {
	_, out, calls, _ := runMgmtRuncmd(t, false, "apache2=install ok unpacked", "isc-dhcp-server=install ok half-configured")
	if !strings.Contains(out, "apt-retry: installing missing packages: apache2 isc-dhcp-server (try 1)") {
		t.Fatalf("unpacked and half-configured packages must be reinstalled, output:\n%s\ncalls:\n%s", out, calls)
	}
}

func TestMgmtRuncmdSkipsTheRetryWhenPackagesAreInstalled(t *testing.T) {
	_, out, calls, _ := runMgmtRuncmd(t, false)
	if strings.Contains(out, "apt-retry:") || strings.Contains(calls, "apt-get install") {
		t.Fatalf("nothing may be reinstalled when every package is present, output:\n%s\ncalls:\n%s", out, calls)
	}
}

func TestServerAndSoftgateRetryMissingPackagesAfterTheMirrorWait(t *testing.T) {
	for name, cloudInit := range map[string]string{
		"server":   prepareCloudInit(sgCloudInitArgs(), false),
		"softgate": prepareCloudInitSG(sgCloudInitArgs(), false),
	} {
		script := shellify(userData(t, cloudInit))
		wait := strings.Index(script, `until getent hosts "$apt_host"`)
		retry := strings.Index(script, "apt-retry: installing missing packages:")
		if wait < 0 || retry < wait {
			t.Errorf("%s: cloud-init's packages step can run before the mirror resolves, so the missing packages must be retried after the wait (wait=%d retry=%d)", name, wait, retry)
		}
		if !strings.Contains(script, "for p in qemu-guest-agent lldpd; do") {
			t.Errorf("%s: the retry must cover qemu-guest-agent and the configured packages", name)
		}
	}
}

func TestServerWaitsForTheNetrisRepositoryAndRetriesNetrisHnp(t *testing.T) {
	script := shellify(userData(t, prepareCloudInit(sgCloudInitArgs(), false)))
	wait := strings.Index(script, "until getent hosts repo.netris.ai")
	install := strings.Index(script, "apt-get update && apt-get install -y netris-hnp && break")
	if wait < 0 || install < wait {
		t.Fatalf("the server must wait for repo.netris.ai before installing netris-hnp, and retry it (wait=%d install=%d)", wait, install)
	}
}

// runSoftgateInstall runs the rendered installer block of the softgate runcmd with a
// stub installer that exits with the given codes in turn, and returns the block's exit
// code and output.
func runSoftgateInstall(t *testing.T, exits ...int) (int, string) {
	t.Helper()
	cloudInit := prepareCloudInitSG(sgCloudInitArgs(), false)
	start := strings.Index(cloudInit, "    rc=1\n    for attempt in 1 2 3; do")
	failed := `echo "netris-install: FAILED after 3 attempts" >&2`
	end := strings.Index(cloudInit, failed)
	if start < 0 || end < 0 {
		t.Fatal("softgate cloud-init must retry the Netris installer and log a final failure")
	}
	// Run the template's own failure branch, including its exit, up to the closing fi.
	fi := strings.Index(cloudInit[end:], "\n    fi\n")
	if fi < 0 {
		t.Fatal("softgate installer failure branch must end with fi")
	}
	block := cloudInit[start:end+fi+len("\n    fi\n")] + "    echo installed\n"
	root := t.TempDir()
	counter := filepath.Join(root, "count")
	codes := make([]string, len(exits))
	for i, c := range exits {
		codes[i] = fmt.Sprint(c)
	}
	stub := "n=$(cat " + counter + " 2>/dev/null || echo 0); n=$((n+1)); echo $n > " + counter +
		"\nset -- " + strings.Join(codes, " ") + "\nshift $((n-1)); exit ${1:-0}\n"
	script := strings.NewReplacer("/etc/resolv.conf", filepath.Join(root, "resolv.conf"),
		"sh /root/netris-install.sh", "sh "+filepath.Join(root, "install.sh"),
		"sleep 30", "true").Replace(block)
	if err := os.WriteFile(filepath.Join(root, "install.sh"), []byte(stub), 0o755); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, "sh", "-c", script)
	out, err := cmd.CombinedOutput()
	code := 0
	if exitErr, ok := err.(*exec.ExitError); ok {
		code = exitErr.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	return code, string(out)
}

func TestSoftgateRetriesTheNetrisInstaller(t *testing.T) {
	code, out := runSoftgateInstall(t, 56, 0)
	if code != 0 || !strings.Contains(out, "installed") || !strings.Contains(out, "attempt 2") {
		t.Fatalf("a failed installer run must be retried, exit %d, output:\n%s", code, out)
	}
	code, out = runSoftgateInstall(t, 56, 56, 56)
	if code == 0 || strings.Contains(out, "installed") || !strings.Contains(out, "FAILED after 3 attempts") {
		t.Fatalf("three failed installer runs must fail cloud-init, exit %d, output:\n%s", code, out)
	}
}

func applyXslt(t *testing.T, xslt, xml string) string {
	t.Helper()
	if _, err := exec.LookPath("xsltproc"); err != nil {
		t.Skip("xsltproc is not installed")
	}
	file := filepath.Join(t.TempDir(), "in.xslt")
	if err := os.WriteFile(file, []byte(strings.TrimSpace(xslt)), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("xsltproc", file, "-")
	cmd.Stdin = strings.NewReader(xml)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("xsltproc: %v\n%s", err, out)
	}
	return string(out)
}

func TestDhcpRangeXsltLimitsTheRange(t *testing.T) {
	out := applyXslt(t, dhcpRangeXslt("10.99.0.10", "10.99.0.199"),
		`<network><name>bmc-net</name><ip address="10.99.0.1" prefix="24"><dhcp><range start="10.99.0.2" end="10.99.0.254"/></dhcp></ip></network>`)
	for _, want := range []string{`<range start="10.99.0.10" end="10.99.0.199"/>`, `address="10.99.0.1"`, `<name>bmc-net</name>`} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in:\n%s", want, out)
		}
	}
	if strings.Contains(out, "10.99.0.254") {
		t.Errorf("the old range is still there:\n%s", out)
	}
}

func TestDomainXsltLogsTheSerialConsole(t *testing.T) {
	out := applyXslt(t, domainXslt(ToTemplate{}),
		`<domain><name>ns-softgate-1</name><devices><console type="pty"><target type="serial" port="0"/></console></devices></domain>`)
	for _, want := range []string{`<console type="pty">`, `<log file="/var/log/libvirt/qemu/ns-softgate-1-serial.log" append="on"/>`, `<target type="serial" port="0"/>`} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in:\n%s", want, out)
		}
	}
}

// recordedDomains registers resources without a real provider and keeps the inputs of each domain.
type recordedDomains struct {
	mu     sync.Mutex // Pulumi registers resources concurrently
	inputs map[string]resource.PropertyMap
}

func (m *recordedDomains) NewResource(args pulumi.MockResourceArgs) (string, resource.PropertyMap, error) {
	if args.TypeToken == "libvirt:index/domain:Domain" {
		m.mu.Lock()
		defer m.mu.Unlock()
		m.inputs[args.Inputs["name"].StringValue()] = args.Inputs
	}
	return args.Name, args.Inputs, nil
}

func (m *recordedDomains) Call(args pulumi.MockCallArgs) (resource.PropertyMap, error) {
	return args.Args, nil
}

func TestStoppedVMsAreCreatedWithoutBooting(t *testing.T) {
	mocks := &recordedDomains{inputs: map[string]resource.PropertyMap{}}
	stopped := []string{"hgx-pod00-su0-h01"}
	err := pulumi.RunErr(func(ctx *pulumi.Context) error {
		provider, err := libvirt.NewProvider(ctx, "p", &libvirt.ProviderArgs{})
		if err != nil {
			return err
		}
		for _, name := range []string{"hgx-pod00-su0-h00", "hgx-pod00-su0-h01"} {
			if _, err := createVM(ctx, provider, name, "hyper", nil, nil, nil, nil, VMResources{memory: 1024, vcpu: 1}, false, stopped); err != nil {
				return err
			}
		}
		return nil
	}, pulumi.WithMocks("project", "stack", mocks))
	if err != nil {
		t.Fatal(err)
	}
	for name, start := range map[string]bool{"hgx-pod00-su0-h00": true, "hgx-pod00-su0-h01": false} {
		for _, input := range []resource.PropertyKey{"running", "autostart"} {
			if got := mocks.inputs[name][input]; !got.IsBool() || got.BoolValue() != start {
				t.Errorf("%s: %s = %v, want %v", name, input, got, start)
			}
		}
	}
}

func TestSoftgateDoesNotWaitForNetworkdAfterTheAgentInstall(t *testing.T) {
	script := shellify(userData(t, prepareCloudInitSG(sgCloudInitArgs(), false)))
	// After the failure branch: a successful install has to reach it too.
	failure := strings.Index(script, "netris-install: FAILED after 3 attempts")
	end := strings.Index(script[max(failure, 0):], "\nfi\n")
	if failure < 0 || end < 0 {
		t.Fatalf("no failure branch found after the install (failure=%d end=%d)", failure, end)
	}
	installed := failure + end
	mask := strings.Index(script, "systemctl mask systemd-networkd-wait-online.service")
	reboot := strings.LastIndex(script, "\nreboot\n")
	if mask < installed || reboot < mask {
		t.Fatalf("networkd's wait must be masked between the install and the reboot (install=%d mask=%d reboot=%d)", installed, mask, reboot)
	}
}
