"""The monitoring stack's GitHub credential: the app's token when configured, else the personal one."""

from __future__ import annotations

import base64
import importlib.util
import io
import json
import subprocess
import time
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"


def load():
    spec = importlib.util.spec_from_file_location("github_credentials_under_test", SCRIPTS / "github_credentials.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.fixture
def app(tmp_path, monkeypatch):
    """The module with the app configured and GitHub replaced by a recorder."""
    key = tmp_path / "key.pem"
    subprocess.run(["openssl", "genrsa", "-out", str(key), "2048"], check=True, capture_output=True)
    monkeypatch.setenv("MONITORING_APP_ID", "123")
    monkeypatch.setenv("MONITORING_APP_KEY_FILE", str(key))
    module = load()
    module.calls, module.fail, module.lifetime = [], False, 3600

    def request(url, bearer, method="GET"):
        if module.fail:
            raise OSError("GitHub is away")
        module.calls.append((method, url, bearer))
        if url.endswith("/installation"):
            return {"id": 7}
        made = sum(1 for call in module.calls if call[0] == "POST")
        expires = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + module.lifetime))
        return {"token": f"app-token-{made}", "expires_at": expires}

    monkeypatch.setattr(module, "_request", request)
    return module, key


def test_without_the_app_the_fallback_is_used(monkeypatch, tmp_path):
    for name in ("MONITORING_APP_ID", "MONITORING_APP_KEY_FILE"):
        monkeypatch.delenv(name, raising=False)
    module = load()
    assert module.token("personal") == "personal"
    assert module.token(None) is None
    monkeypatch.setenv("MONITORING_APP_ID", "123")
    monkeypatch.setenv("MONITORING_APP_KEY_FILE", str(tmp_path / "missing.pem"))
    assert module.token("personal") == "personal", "an app without its key file is not configured"


def test_the_app_token_is_reused_and_renewed_before_it_expires(app):
    module, _ = app
    assert module.token("personal") == "app-token-1"
    assert module.token("personal") == "app-token-1"
    assert [call[1].rsplit("/", 1)[1] for call in module.calls] == ["installation", "access_tokens"]

    module._cache["expires"] = time.time() + module.RENEW_BEFORE_SECONDS - 5
    assert module.token("personal") == "app-token-2"


def test_github_is_asked_with_a_jwt_the_apps_key_verifies(app, tmp_path):
    module, key = app
    module.token("personal")
    header, claims, signature = module.calls[0][2].split(".")

    def decode(part):
        return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))

    assert json.loads(decode(header))["alg"] == "RS256"
    assert json.loads(decode(claims))["iss"] == "123"
    public, signed = tmp_path / "public.pem", tmp_path / "signature"
    subprocess.run(["openssl", "rsa", "-in", str(key), "-pubout", "-out", str(public)], check=True, capture_output=True)
    signed.write_bytes(decode(signature))
    subprocess.run(
        ["openssl", "dgst", "-sha256", "-verify", str(public), "-signature", str(signed)],
        input=f"{header}.{claims}".encode(),
        check=True,
        capture_output=True,
    )


def test_a_failing_app_keeps_a_live_token_then_falls_back_without_hammering(app):
    module, _ = app
    assert module.token("personal") == "app-token-1"
    module.fail = True
    module._cache["expires"] = time.time() + 30
    assert module.token("personal") == "app-token-1", "still valid: keep it"

    module._cache["expires"] = time.time() - 1
    assert module.token("personal") == "personal"
    module.fail = False
    assert module.token("personal") == "personal", "not asked again before the retry delay"
    module._cache["retry_at"] = 0
    assert module.token("personal") == "app-token-2"


def test_the_collectors_ask_for_the_token_at_each_request(monkeypatch):
    """Their processes outlive an app token, so no header may keep a copy."""
    monkeypatch.syspath_prepend(str(SCRIPTS))
    import ci_observe_prs
    import ci_observe_trends
    import github_credentials

    issued = iter(["first", "second", "third", "fourth"])
    monkeypatch.setattr(github_credentials, "token", lambda fallback=None: next(issued))
    backfill = ci_observe_prs.StandaloneAPI()  # takes "first" to check that a credential exists
    assert backfill.headers["Authorization"] == "token second"
    assert backfill.headers["Authorization"] == "token third"
    assert ci_observe_trends.ArtifactFetcher().headers["Authorization"] == "Bearer fourth"


def test_the_exporter_builds_its_headers_from_the_current_token(wfe, monkeypatch):
    exporter = wfe.WorkflowExporter.__new__(wfe.WorkflowExporter)
    exporter._headers = None
    issued = iter(["one", "two"])
    monkeypatch.setattr(wfe.github_credentials, "token", lambda fallback=None: next(issued))
    assert exporter.headers["Authorization"] == "token one"
    assert exporter.headers["Authorization"] == "token two"
    exporter.headers = {"Authorization": "token given"}
    assert exporter.headers == {"Authorization": "token given"}


def test_a_token_that_expired_while_renewal_was_failing_is_not_used(app, monkeypatch):
    """A failing renewal can take as long as its timeouts: judge the old token by the time after it."""
    module, _ = app
    assert module.token("personal") == "app-token-1"
    clock = [time.time()]
    monkeypatch.setattr(module.time, "time", lambda: clock[0])
    module._cache["expires"] = clock[0] + 40

    def slow_failure():
        clock[0] += 90
        raise OSError("timed out")

    monkeypatch.setattr(module, "_new_token", slow_failure)
    assert module.token("personal") == "personal"


def test_the_audit_asks_for_the_token_at_each_request_and_retry(monkeypatch):
    monkeypatch.syspath_prepend(str(SCRIPTS))
    import ci_observe_audit as audit
    import github_credentials

    issued = iter(["first", "second", "third"])
    monkeypatch.setattr(github_credentials, "token", lambda fallback=None: next(issued))
    monkeypatch.setattr(audit, "RETRY_PAUSES", (0,))
    sent = []

    def urlopen(request, timeout):
        sent.append(request.get_header("Authorization"))
        if len(sent) == 1:
            raise OSError("connection reset")
        answer = io.BytesIO(b"{}")
        answer.headers = {}
        return answer

    monkeypatch.setattr(audit.urllib.request, "urlopen", urlopen)
    audit.GitHub()._urlopen("https://api.github.invalid/x")
    assert sent == ["token first", "token second"]

    given = audit.GitHub("mine")
    given._urlopen("https://api.github.invalid/x")
    assert sent[-1] == "token mine", "a token handed to the client is kept"


def test_the_retry_delay_starts_when_the_renewal_failed(app, monkeypatch):
    """An attempt that took longer than the delay must not be retried at once."""
    module, _ = app
    clock = [time.time()]
    monkeypatch.setattr(module.time, "time", lambda: clock[0])
    attempts = []

    def slow_failure():
        attempts.append(clock[0])
        clock[0] += module.RETRY_AFTER_SECONDS + 30
        raise OSError("timed out")

    monkeypatch.setattr(module, "_new_token", slow_failure)
    assert module.token("personal") == "personal"
    assert module.token("personal") == "personal"
    assert len(attempts) == 1
    clock[0] += module.RETRY_AFTER_SECONDS + 1
    assert module.token("personal") == "personal"
    assert len(attempts) == 2
