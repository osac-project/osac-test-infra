"""Return the verified whole-disk by-id path from the management RHCOS node."""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
from collections.abc import Iterator
from pathlib import Path
from typing import Any


def read(*args: str) -> str:
    return subprocess.check_output(args, text=True).strip()


def role_serial(disk: dict[str, Any]) -> bytes:
    # QEMU SCSI VPD page 0x80 contains the raw unit serial. udev
    # can decorate the serial when it builds persistent names.
    path = Path("/sys/class/block") / Path(disk["kname"]).name / "device/vpd_pg80"
    try:
        page = path.read_bytes()
    except FileNotFoundError:
        return b""
    if len(page) < 4 or page[1] != 0x80 or int.from_bytes(page[2:4], "big") != len(page) - 4:
        raise ValueError("invalid SCSI unit serial page")
    return page[4:]


def device_numbers(device: dict[str, Any]) -> Iterator[str]:
    yield device["maj:min"]
    for child in device.get("children", []):
        yield from device_numbers(child)


def select_path() -> str:
    devices = json.loads(read("lsblk", "--json", "--paths", "--output", "NAME,KNAME,TYPE,MAJ:MIN,RO,MOUNTPOINTS"))[
        "blockdevices"
    ]
    disks = [device for device in devices if device["type"] == "disk"]
    matches = [disk for disk in disks if role_serial(disk) == b"osac-lvms-data"]
    if len(matches) != 1:
        raise ValueError(f"expected one whole disk with serial osac-lvms-data, found {len(matches)}")
    disk = matches[0]
    for mount in ("/boot", "/sysroot"):
        number = read("findmnt", "-rn", "-o", "MAJ:MIN", "--target", mount)
        parents = [d for d in disks if number in device_numbers(d)]
        if not parents:
            raise ValueError(f"cannot identify the disk backing {mount}")
        if disk in parents:
            raise ValueError(f"disk with serial osac-lvms-data backs {mount}")
    path = Path(disk["name"])
    holders = Path("/sys/class/block") / Path(disk["kname"]).name / "holders"
    if disk["ro"] or disk.get("children") or any(disk["mountpoints"]) or any(holders.iterdir()):
        raise ValueError("disk with serial osac-lvms-data is read-only or in use")
    if json.loads(read("wipefs", "--no-act", "--json", "--output", "TYPE", "--", str(path)))["signatures"]:
        raise ValueError("disk with serial osac-lvms-data has existing signatures")
    links = read("udevadm", "info", "--query=symlink", "--root", "--name", str(path)).split()
    for name in sorted(links):
        if not re.fullmatch(r"/dev/disk/by-id/[A-Za-z0-9][A-Za-z0-9._:+-]*", name):
            continue
        link = Path(name)
        try:
            if not link.is_symlink() or link.resolve(strict=True) != path:
                continue
            info = link.stat()
        except (OSError, RuntimeError):
            continue
        numbers = f"{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}"
        if stat.S_ISBLK(info.st_mode) and numbers == disk["maj:min"]:
            return name
    raise ValueError("no usable whole-disk by-id symlink for serial osac-lvms-data")


if __name__ == "__main__":
    try:
        print(select_path())
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"LVMS disk preflight: {exc}") from exc
