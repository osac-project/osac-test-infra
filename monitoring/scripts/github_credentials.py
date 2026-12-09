#!/usr/bin/env python3
"""The GitHub credential of the monitoring stack.

With the read-only monitoring app configured (MONITORING_APP_ID and
MONITORING_APP_KEY_FILE), token() is a short-lived installation token, renewed
before it expires. Without it, token() is the fallback the caller passes: the
personal token in PRIVATE_GITHUB_TOKEN.

Run directly to print an app token for a shell step; exits 1 and prints nothing
when the app is not configured or GitHub gives no token. Standard library and
the openssl command only, so it runs in the exporter image and on the host.
"""

from __future__ import annotations

import base64
import calendar
import json
import logging
import os
import subprocess
import sys
import threading
import time
import urllib.request

# Renew while the token still has this long to live, so that a job that took it
# just before keeps working.
RENEW_BEFORE_SECONDS = 600
# After a failure, how long before GitHub is asked again.
RETRY_AFTER_SECONDS = 60

logger = logging.getLogger("github_credentials")

_lock = threading.Lock()
_cache: dict = {"token": None, "expires": 0.0, "retry_at": 0.0}


def app_configured() -> bool:
    key_file = os.getenv("MONITORING_APP_KEY_FILE")
    return bool(os.getenv("MONITORING_APP_ID") and key_file and os.path.isfile(key_file))


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _app_jwt(app_id: str, key_file: str, now: float) -> str:
    claims = {"iat": int(now) - 60, "exp": int(now) + 300, "iss": app_id}
    unsigned = _b64url(b'{"alg":"RS256","typ":"JWT"}') + "." + _b64url(json.dumps(claims).encode())
    signed = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", key_file],
        input=unsigned.encode(),
        capture_output=True,
        check=True,
        timeout=30,
    )
    return unsigned + "." + _b64url(signed.stdout)


def _request(url: str, bearer: str, method: str = "GET") -> dict:
    request = urllib.request.Request(
        url,
        method=method,
        headers={"Authorization": f"Bearer {bearer}", "Accept": "application/vnd.github+json"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def _new_token() -> tuple[str, float]:
    api = os.getenv("API_URL", "https://api.github.com")
    org = os.getenv("GITHUB_ORG", "osac-project")
    jwt = _app_jwt(os.environ["MONITORING_APP_ID"], os.environ["MONITORING_APP_KEY_FILE"], time.time())
    installation = _request(f"{api}/orgs/{org}/installation", jwt)["id"]
    made = _request(f"{api}/app/installations/{installation}/access_tokens", jwt, method="POST")
    return made["token"], float(calendar.timegm(time.strptime(made["expires_at"], "%Y-%m-%dT%H:%M:%SZ")))


def token(fallback: str | None = None) -> str | None:
    """The token to call GitHub with now. Ask each time; do not keep it."""
    if not app_configured():
        return fallback
    with _lock:
        now = time.time()
        if _cache["token"] and _cache["expires"] - now > RENEW_BEFORE_SECONDS:
            return _cache["token"]
        if now >= _cache["retry_at"]:
            try:
                _cache["token"], _cache["expires"] = _new_token()
                logger.info("using a token of the monitoring GitHub app")
                return _cache["token"]
            except Exception as error:  # noqa: BLE001 - a failure must not stop collection
                _cache["retry_at"] = time.time() + RETRY_AFTER_SECONDS  # from the failure
                logger.error("no token from the monitoring GitHub app: %s", error)
        # An older app token that has not expired yet is still good. Judged by
        # the time now: a failing renewal can take as long as its timeouts.
        if _cache["token"] and _cache["expires"] > time.time():
            return _cache["token"]
        return fallback


def main() -> int:
    logging.basicConfig(level=logging.INFO, stream=sys.stderr, format="%(message)s")
    value = token()
    if not value:
        return 1
    print(value)
    return 0


if __name__ == "__main__":
    sys.exit(main())
