"""Find osac calls on the CI setup path.

Walks the CI setup playbooks (setup-bmc, setup-bmaas, setup-vmaas, setup-caas,
setup-storage, which cover setup-full and prepare-suite) through roles:,
include_role/import_role (tasks_from picks tasks/<X>.yml, otherwise main.yml)
and include_tasks/import_tasks, then greps the reached files. Comment lines are
ignored. Collection roles (dotted names) are external and skipped; a local role
or file that is referenced but missing is an error.

The walk fails closed: an include or roles: item it cannot parse, or a walked
role whose meta/main.yml declares dependencies (which are not walked), raises an error.

Usage: ci_setup_no_osac_calls.py [--list] [--scan FILE...] [--walk-root DIR]
--walk-root DIR walks every DIR/playbooks/*.yml with roles in DIR/roles (self-test).
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NETRIS = ROOT / "infra" / "netris"
ROLES = NETRIS / "roles"
START = ["setup-bmc", "setup-bmaas", "setup-vmaas", "setup-caas", "setup-storage"]

PATTERNS = [
    r"/api/private/",
    r"fulfillment-internal-api",
    r"fulfillment-api",
    r"/api/controller/v2/job_templates",
    r"\bosac\s+(--tenant|--private|get|create|delete|edit|login|describe)\b",
    r"^\s*-\s+['\"]?osac['\"]?\s*$",  # argv list item
    r"\[\s*['\"]?osac['\"]?\s*[,\]]",  # [osac, ...]
]
COMPILED = [re.compile(p) for p in PATTERNS]

ROLE_ITEM = re.compile(r"^(\s*)-\s+(?:(?:role|name):\s*)?([A-Za-z0-9_.\-]+)\s*$")
ROLE_ITEM_INLINE = re.compile(r"^(\s*)-\s*\{(.*)\}\s*$")
ROLES_INLINE = re.compile(r"^\s*roles:\s*\[(.*)\]\s*$")
INCLUDE_ROLE = re.compile(r"""^(\s*)(?:-\s+)?(['"]?)(?:[\w.]*\.)?(?:include|import)_role\2:\s*(.*)$""")
INCLUDE_FILE = re.compile(
    r"""^(\s*)(?:-\s+)?(['"]?)(?:[\w.]*\.)?(?:include_tasks|import_tasks|import_playbook)\2:\s*(.*)$"""
)
FILE_VALUE = re.compile(r"""(?:^|[\s{,])(?:file|_raw_params):\s*['"]?([^\s'",}]+)""")


class GuardError(Exception):
    pass


def is_comment(line: str) -> bool:
    return line.lstrip().startswith("#")


def indent(line: str) -> int:
    return len(line) - len(line.lstrip())


def rel(path: Path) -> Path:
    return path.relative_to(ROOT) if path.is_relative_to(ROOT) else path


def check_role_meta(base: Path) -> None:
    """Fail closed when a walked role declares meta dependencies, which the walk does not follow."""
    meta = base / "meta" / "main.yml"
    if not meta.is_file():
        return
    lines = [ln for ln in meta.read_text().splitlines() if ln.strip() and not is_comment(ln)]
    for n, line in enumerate(lines):
        m = re.match(r"^dependencies:\s*(.*)$", line)
        if not m:
            continue
        rest = re.sub(r"\s+#.*$", "", m.group(1)).strip()
        if rest and rest not in ("[]", "null", "~"):
            raise GuardError(f"role meta dependencies are not walked: {rel(meta)}: {line.strip()}")
        # Block or flow-style values on the following lines ("- role: x" or "[x]").
        if not rest and n + 1 < len(lines):
            nxt = lines[n + 1]
            if indent(nxt) > indent(line) or nxt.lstrip().startswith("-"):
                raise GuardError(f"role meta dependencies are not walked: {rel(meta)}: {nxt.strip()}")


def role_name_from_inline(text: str, where: str) -> str:
    m = re.search(r"(?:^|[\s,{])(?:role|name):\s*['\"]?([A-Za-z0-9_.\-]+)", text)
    if not m:
        raise GuardError(f"cannot parse roles item at {where}: {text.strip()}")
    return m.group(1)


def role_tasks_file(role: str, tasks_from: str | None) -> Path | None:
    if "." in role:
        return None  # external collection role
    base = ROLES / role
    if not base.is_dir():
        raise GuardError(f"referenced role does not exist: {role}")
    path = base / "tasks" / f"{tasks_from or 'main'}.yml"
    if not path.is_file():
        raise GuardError(f"referenced role file does not exist: {rel(path)}")
    check_role_meta(base)
    return path


def references(path: Path) -> list[Path]:
    """Files directly referenced from one playbook or task file."""
    out: list[Path] = []
    lines = path.read_text().splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        if is_comment(line):
            i += 1
            continue
        m = ROLES_INLINE.match(line)
        if m:
            for item in filter(None, (part.strip() for part in m.group(1).split(","))):
                target = role_tasks_file(role_name_from_inline(f"role: {item}", f"{rel(path)}:{i + 1}"), None)
                if target:
                    out.append(target)
            i += 1
            continue
        if re.match(r"^\s*roles:\s*\S", line):
            raise GuardError(f"cannot parse roles: at {rel(path)}:{i + 1}: {line.strip()}")
        if re.match(r"^\s*roles:\s*$", line):
            base = indent(line)
            item_indent: int | None = None
            j = i + 1
            while j < len(lines):
                nxt = lines[j]
                if nxt.strip() and not is_comment(nxt) and indent(nxt) <= base and not nxt.lstrip().startswith("-"):
                    break
                if nxt.strip() and not is_comment(nxt) and nxt.lstrip().startswith("-"):
                    if item_indent is None:
                        item_indent = indent(nxt)
                    if indent(nxt) == item_indent:
                        where = f"{rel(path)}:{j + 1}"
                        inline = ROLE_ITEM_INLINE.match(nxt)
                        simple = ROLE_ITEM.match(nxt)
                        if inline:
                            name = role_name_from_inline(inline.group(2), where)
                        elif simple:
                            name = simple.group(2)
                        elif re.match(r"^\s*-\s+(?:role|name):\s*['\"]?([A-Za-z0-9_.\-]+)['\"]?\s*(#.*)?$", nxt):
                            name = role_name_from_inline(nxt.lstrip()[1:], where)
                        elif re.match(r"^\s*-\s*$", nxt):
                            raise GuardError(f"cannot parse roles item at {where}")
                        else:
                            raise GuardError(f"cannot parse roles item at {where}: {nxt.strip()}")
                        target = role_tasks_file(name, None)
                        if target:
                            out.append(target)
                j += 1
            i = j
            continue
        m = INCLUDE_ROLE.match(line)
        if m:
            base, rest = len(m.group(1)), m.group(3)
            block = [rest] if rest else []
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or indent(lines[j]) > base):
                block.append(lines[j])
                j += 1
            text = "\n".join(block)
            name = re.search(r"(?:^|\s)(?:name|role)[:=]\s*['\"]?([A-Za-z0-9_.\-]+)", text)
            tf = re.search(r"tasks_from[:=]\s*['\"]?([A-Za-z0-9_.\-]+)['\"]?\s*(?:$|[\s,}#])", text, re.M)
            if not name:
                raise GuardError(f"cannot parse include_role at {rel(path)}:{i + 1}")
            if re.search(r"tasks_from[:=]", text) and not tf:
                raise GuardError(f"cannot resolve tasks_from at {rel(path)}:{i + 1}: {text.strip()}")
            target = role_tasks_file(name.group(1), tf.group(1) if tf else None)
            if target:
                out.append(target)
            i += 1
            continue
        m = INCLUDE_FILE.match(line)
        if m:
            where = f"{rel(path)}:{i + 1}"
            base, rest = len(m.group(1)), m.group(3).strip()
            if rest.startswith("#"):
                rest = ""
            if not rest:
                # Block form: the file is a child key (file: or _raw_params:).
                j = i + 1
                child = None
                while j < len(lines) and (not lines[j].strip() or indent(lines[j]) > base):
                    if not is_comment(lines[j]):
                        child = child or FILE_VALUE.search(lines[j])
                    j += 1
                if not child:
                    raise GuardError(f"cannot parse include at {where}")
                value = child.group(1)
            elif "{{" in rest:
                raise GuardError(f"dynamic include cannot be walked: {where}: {rest}")
            elif rest.startswith("{") or rest.startswith("file:") or rest.startswith("_raw_params:"):
                fm = FILE_VALUE.search(rest)
                if not fm:
                    raise GuardError(f"cannot parse include at {where}: {rest}")
                value = fm.group(1)
            else:
                value = re.sub(r"\s+#.*$", "", rest).strip("'\"")
            if "{{" in value:
                raise GuardError(f"dynamic include cannot be walked: {where}: {value}")
            target = path.parent / value
            if not target.is_file():
                raise GuardError(f"referenced file does not exist: {where}: {value}")
            out.append(target)
        i += 1
    return out


def walk(walk_root: Path | None = None) -> list[Path]:
    global ROLES
    seen: list[Path] = []
    queue: list[Path] = []
    if walk_root is not None:
        ROLES = walk_root / "roles"
        queue = sorted((walk_root / "playbooks").glob("*.yml"))
    for name in START if walk_root is None else []:
        p = NETRIS / "playbooks" / f"{name}.yml"
        if not p.is_file():
            raise GuardError(f"setup playbook does not exist: {rel(p)}")
        queue.append(p)
    while queue:
        p = queue.pop(0)
        if p in seen:
            continue
        seen.append(p)
        queue.extend(references(p))
    return seen


def scan(files: list[Path]) -> list[str]:
    hits: list[str] = []
    for f in files:
        shown = rel(f)
        for n, line in enumerate(f.read_text().splitlines(), 1):
            if is_comment(line):
                continue
            for pat in COMPILED:
                if pat.search(line):
                    hits.append(f"{shown}:{n}: {line.strip()}   [pattern: {pat.pattern}]")
                    break
    return hits


def main(argv: list[str]) -> int:
    try:
        if argv and argv[0] == "--scan":
            hits = scan([Path(a).resolve() for a in argv[1:]])
        else:
            root = Path(argv[1]).resolve() if argv and argv[0] == "--walk-root" else None
            files = walk(root)
            print("scanned files:")
            for f in files:
                print(f"  {rel(f)}")
            if argv and argv[0] == "--list":
                return 0
            hits = scan(files)
    except GuardError as err:
        print(f"ERROR: {err}", file=sys.stderr)
        return 2
    for h in hits:
        print(h)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
