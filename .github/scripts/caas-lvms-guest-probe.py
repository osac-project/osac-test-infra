# Runs inside the management RHCOS node after the opted-in CaaS clone boots.
# Find the unused whole disk by serial, verify a persistent link and print it.
# If the disk or its link cannot be verified, exit with an error.
#
# For example, osac-lvms-data may match /dev/sda or /dev/sdb. If the guest
# created a usable link named /dev/disk/by-id/scsi-example-data, the probe
# prints just that path.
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
    # Read the raw QEMU SCSI serial from sysfs because udev may decorate it
    # when it builds persistent names.
    path = Path("/sys/class/block") / Path(disk["kname"]).name / "device/vpd_pg80"
    try:
        page = path.read_bytes()
    except FileNotFoundError:
        return b""
    # Check the page type and length before trusting the serial bytes.
    if len(page) < 4 or page[1] != 0x80 or int.from_bytes(page[2:4], "big") != len(page) - 4:
        raise ValueError("invalid SCSI unit serial page")
    return page[4:]


def device_numbers(device: dict[str, Any]) -> Iterator[str]:
    yield device["maj:min"]
    for child in device.get("children", []):
        yield from device_numbers(child)


def select_path() -> str:
    # lsblk supplies the device tree, paths, IDs, mounts and read-only status.
    devices = json.loads(read("lsblk", "--json", "--paths", "--output", "NAME,KNAME,TYPE,MAJ:MIN,RO,MOUNTPOINTS"))[
        "blockdevices"
    ]
    disks = [device for device in devices if device["type"] == "disk"]
    matches = [disk for disk in disks if role_serial(disk) == b"osac-lvms-data"]
    if len(matches) != 1:
        raise ValueError(f"expected one whole disk with serial osac-lvms-data, found {len(matches)}")
    disk = matches[0]
    # Match the major/minor IDs from findmnt against the device tree to trace
    # each mount back to its whole disk through partitions or other layers.
    for mount in ("/boot", "/sysroot"):
        number = read("findmnt", "-rn", "-o", "MAJ:MIN", "--target", mount)
        parents = [d for d in disks if number in device_numbers(d)]
        if not parents:
            raise ValueError(f"cannot identify the disk backing {mount}")
        if disk in parents:
            raise ValueError(f"disk with serial osac-lvms-data backs {mount}")
    path = Path(disk["name"])
    # Partitions and mounts can indicate use. Holders reveal block-device
    # consumers that a mount check can miss.
    holders = Path("/sys/class/block") / Path(disk["kname"]).name / "holders"
    if disk["ro"] or disk.get("children") or any(disk["mountpoints"]) or any(holders.iterdir()):
        raise ValueError("disk with serial osac-lvms-data is read-only or in use")
    # Signatures can remain on an unmounted disk. With --no-act, wipefs only reads them.
    if json.loads(read("wipefs", "--no-act", "--json", "--output", "TYPE", "--", str(path)))["signatures"]:
        raise ValueError("disk with serial osac-lvms-data has existing signatures")
    # Ask udevadm for the links the guest actually created, since their names vary.
    links = read("udevadm", "info", "--query=symlink", "--root", "--name", str(path)).split()
    for name in sorted(links):
        if not re.fullmatch(r"/dev/disk/by-id/[A-Za-z0-9][A-Za-z0-9._:+-]*", name):
            continue
        link = Path(name)
        try:
            # A recorded link can be stale or point to a different device.
            if not link.is_symlink() or link.resolve(strict=True) != path:
                continue
            info = link.stat()
        except (OSError, RuntimeError):
            continue
        # Require a live block device with the same ID as the selected whole disk.
        numbers = f"{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}"
        if stat.S_ISBLK(info.st_mode) and numbers == disk["maj:min"]:
            return name
    raise ValueError("no usable whole-disk by-id symlink for serial osac-lvms-data")


if __name__ == "__main__":
    # Reserve stdout for the path the runner checks. Errors go to stderr.
    try:
        print(select_path())
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"LVMS disk preflight: {exc}") from exc
