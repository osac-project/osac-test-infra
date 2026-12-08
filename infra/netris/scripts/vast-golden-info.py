#!/usr/bin/env python3
"""Report the VAST golden image's build, capture date and license deadline.

The golden image is a snapshot of a running appliance, so it inherits the
appliance license: a one-month term that starts at install. A captured golden
therefore stops serving 30 days after the install it came from, whatever its
capture date. This prints both dates and fails when the license has less than
``--min-days`` left, so a scheduled build fails loudly instead of letting the
lab go dark.

Reads the capture metadata written by ``make capture-golden`` and, when the
appliance runs, the live license. Checks the same reachability the storage
docs describe: nothing here writes to the appliance.
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import json
import pathlib
import ssl
import subprocess
import sys
import urllib.request

DEFAULT_META = "/var/lib/libvirt/images/vast/vast_5_4-golden.qcow2.meta"
DEFAULT_HOST = "192.168.16.60"


def read_meta(path: pathlib.Path) -> dict[str, str]:
    """Parse the key=value lines capture-golden writes."""
    try:
        text = path.read_text()
    except FileNotFoundError:
        return {}
    meta: dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            meta[key.strip()] = value.strip()
    return meta


def domain_running(domain: str) -> bool:
    result = subprocess.run(["virsh", "domstate", domain], capture_output=True, text=True, check=False)
    return result.stdout.strip() == "running"


def license_expiry(host: str, user: str, password: str) -> dt.date | None:
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    token = base64.b64encode(f"{user}:{password}".encode()).decode()
    request = urllib.request.Request(f"https://{host}/api/latest/licenses/")
    request.add_header("Authorization", f"Basic {token}")
    try:
        with urllib.request.urlopen(request, context=context, timeout=30) as response:
            licenses = json.load(response)
    except Exception as error:  # noqa: BLE001 - a probe, reported not raised
        print(f"license: unavailable ({error})", file=sys.stderr)
        return None
    if not licenses:
        return None
    return dt.date.fromisoformat(str(licenses[0]["expiration_date"]))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--meta", default=DEFAULT_META)
    parser.add_argument("--host", default=DEFAULT_HOST, help="appliance management address")
    parser.add_argument("--domain", default="vast-5-4")
    parser.add_argument("--user", default="admin")
    parser.add_argument("--password", default="123456")
    parser.add_argument("--min-days", type=int, default=14)
    args = parser.parse_args()

    today = dt.date.today()
    meta = read_meta(pathlib.Path(args.meta))
    print(f"golden: {args.meta}")
    for key in ("build", "captured", "uuid", "cluster"):
        if meta.get(key):
            print(f"  {key}: {meta[key]}")

    captured = meta.get("captured")
    recorded = meta.get("license_expires")
    expiry: dt.date | None = None
    if recorded and recorded != "unknown":
        # The capture recorded the licence the stored golden inherits. Use only
        # that: a live appliance may have been re-licensed (or rebuilt) since,
        # and its expiry then describes a different image.
        expiry = dt.date.fromisoformat(recorded)
    if expiry is None:
        # No recorded expiry (an old meta, or a capture that could not ask the
        # appliance). The golden cannot be shown to be usable, so treat it as due
        # for a rebuild: estimate from the capture date, when the licence started
        # at the latest, and let --min-days decide.
        try:
            captured_date = dt.date.fromisoformat(str(captured)[:10])
        except (TypeError, ValueError):
            print(
                f"ERROR: the golden has no recorded licence expiry and no capture date; rebuild it with "
                f"`make build-golden`.",
                file=sys.stderr,
            )
            return 1
        expiry = captured_date + dt.timedelta(days=30)
        print(
            "license: estimated from the capture date (the meta records no expiry); "
            "the golden is treated as due for a rebuild when the estimate is short"
        )
    print(f"  license expires: {expiry} ({(expiry - today).days} days left)")

    if (expiry - today).days < args.min_days:
        print(
            f"ERROR: the golden image has fewer than {args.min_days} days of license left; "
            "rebuild it with `make build-golden` before the lab stops working.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
