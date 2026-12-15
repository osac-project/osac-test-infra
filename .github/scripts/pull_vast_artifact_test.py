#!/usr/bin/env python3
"""Tests for infra/netris/scripts/pull-vast-artifact.sh.

A fake registry serves /v2/auth, manifests and blobs over plain HTTP, so the
puller runs unmodified (PULL_SCHEME=http) against artifacts the test builds:

  * zstd-compressed parts   -- the shape push-golden now publishes
  * raw parts               -- the shape published before compression
  * a corrupt compressed blob -- digest valid, frame broken: must not publish
  * a stale part on disk    -- an interrupted earlier attempt must refetch it
  * a legacy single layer   -- the ranged fallback, forced with PULL_SINGLE_MAX

Run: python3 -I .github/scripts/pull_vast_artifact_test.py
"""

from __future__ import annotations

import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "infra/netris/scripts/pull-vast-artifact.sh"
PART_TYPE = "application/vnd.osac.vast-golden.qcow2.part"
PART_ZSTD_TYPE = "application/vnd.osac.vast-golden.qcow2.part.zstd"
META_TYPE = "application/vnd.osac.vast-golden.meta"
CHUNK = 1024 * 1024


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class Registry:
    """Serves one artifact per tag; blobs are addressed by their own digest."""

    def __init__(self) -> None:
        self.tags: dict[str, dict] = {}
        self.blobs: dict[str, bytes] = {}
        # digest -> (body-GET number to cut, bytes to send): the first GET a
        # client makes is the redirect probe, so the cut lands on the download.
        self.cut_at: dict[str, tuple[int, int]] = {}
        self.hits: dict[str, int] = {}
        # Range headers received per digest, so a test can prove a resume
        self.ranged: dict[str, list[str]] = {}
        registry = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args: object) -> None:  # keep the test output clean
                pass

            def _send(self, code: int, body: bytes = b"", headers: dict | None = None) -> None:
                self.send_response(code)
                for key, value in (headers or {}).items():
                    self.send_header(key, value)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                if self.path.startswith("/v2/auth"):
                    self._send(200, json.dumps({"token": "test-token"}).encode())
                    return
                if "/manifests/" in self.path:
                    tag = self.path.rsplit("/", 1)[1]
                    manifest = registry.tags.get(tag)
                    if manifest is None:
                        self._send(404, b"no such tag")
                        return
                    self._send(200, json.dumps(manifest).encode())
                    return
                if "/blobs/" in self.path:
                    digest = self.path.rsplit("/", 1)[1]
                    body = registry.blobs.get(digest)
                    if body is None:
                        self._send(404, b"no such blob")
                        return
                    rng = self.headers.get("Range")
                    if os.environ.get("REG_DEBUG"):
                        print(f"REQ {digest[:20]} range={rng} hits={registry.hits.get(digest, 0) + 1}", file=sys.stderr)
                    # bytes=0-0 is the redirect probe, not a download.
                    if rng and rng != "bytes=0-0" and digest in registry.ranged:
                        registry.ranged[digest].append(rng.split("=", 1)[1])
                    registry.hits[digest] = registry.hits.get(digest, 0) + 1
                    if not rng and digest in registry.cut_at and registry.hits[digest] == registry.cut_at[digest][0]:
                        sent = registry.cut_at.pop(digest)[1]
                        self.send_response(200)
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body[:sent])
                        self.wfile.flush()
                        self.close_connection = True
                        return
                    if rng:
                        start, _, end = rng.split("=", 1)[1].partition("-")
                        first = int(start)
                        # curl's -C - sends an open-ended "bytes=N-".
                        last = int(end) if end else len(body) - 1
                        self._send(206, body[first : last + 1], {"Content-Range": f"bytes {first}-{last}/{len(body)}"})
                        return
                    self._send(200, body)
                    return
                self._send(404, b"")

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def stop(self) -> None:
        self.server.shutdown()

    def add_blob(self, data: bytes) -> str:
        digest = f"sha256:{sha256(data)}"
        self.blobs[digest] = data
        return digest

    def publish(
        self,
        tag: str,
        layers: list[tuple[bytes, str, str]],
        annotations: dict | None = None,
        media_type: str = "application/vnd.oci.image.manifest.v1+json",
    ) -> None:
        """layers: (bytes as stored, media type, title)."""
        self.tags[tag] = {
            "schemaVersion": 2,
            "mediaType": media_type,
            "annotations": annotations or {},
            "layers": [
                {
                    "mediaType": media,
                    "digest": self.add_blob(data),
                    "size": len(data),
                    "annotations": {"org.opencontainers.image.title": title},
                }
                for data, media, title in layers
            ],
        }

    def ref(self, tag: str) -> str:
        return f"127.0.0.1:{self.port}/test/golden:{tag}"


def zstd(data: bytes) -> bytes:
    return subprocess.run(["zstd", "-3", "-c"], input=data, capture_output=True, check=True).stdout


class PullTest(unittest.TestCase):
    def setUp(self) -> None:
        self.registry = Registry()
        self.addCleanup(self.registry.stop)
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.dest = self.tmp / "dest"
        # 3.5 MiB: three 1 MiB parts plus a half part, so the last-part length
        # check is exercised too. Pseudo-random on purpose: repeated bytes give
        # every part the same digest, which hides which request is which.
        self.data = random.Random(1234).randbytes(3 * CHUNK + CHUNK // 2)
        self.parts = [self.data[i : i + CHUNK] for i in range(0, len(self.data), CHUNK)]

    def pull(self, tag: str, *media: str, env: dict | None = None) -> subprocess.CompletedProcess:
        environment = {
            "PATH": os.environ["PATH"],
            "PULL_SCHEME": "http",
            "QUAY_USER": "test",
            "QUAY_PASSWORD": "test",
            "PULL_PARALLEL": "2",
            **(env or {}),
        }
        media_types = media or (PART_ZSTD_TYPE, PART_TYPE, META_TYPE)
        args = [str(SCRIPT), "--ref", self.registry.ref(tag), "--dest-dir", str(self.dest)]
        for media_type in media_types:
            args += ["--media-type", media_type]
        return subprocess.run(args, capture_output=True, text=True, env=environment, timeout=300)

    def final(self) -> Path:
        return self.dest / "golden.qcow2"

    def assert_pulled(self, result: subprocess.CompletedProcess) -> None:
        self.assertEqual(result.returncode, 0, f"pull failed:\n{result.stdout}\n{result.stderr}")
        self.assertTrue(self.final().exists(), "no golden file")
        self.assertEqual(sha256(self.final().read_bytes()), sha256(self.data))
        self.assertEqual(list(self.dest.glob("*.part-*")), [], "compressed parts were left behind")

    def annotations(self, **overrides: str) -> dict:
        base = {
            "osac.vast.part-name": "golden.qcow2",
            "osac.vast.part-count": str(len(self.parts)),
            "osac.vast.full-sha256": sha256(self.data),
            "osac.vast.part-size": str(CHUNK),
            "osac.vast.full-size": str(len(self.data)),
        }
        base.update(overrides)
        return base

    def test_compressed_parts_assemble(self) -> None:
        self.registry.publish(
            "v1",
            [(zstd(p), PART_ZSTD_TYPE, f"golden.qcow2.part-{i:03d}.zst") for i, p in enumerate(self.parts)],
            self.annotations(**{"osac.vast.part-compression": "zstd"}),
        )
        result = self.pull("v1")
        self.assert_pulled(result)
        self.assertIn("pulled:", result.stdout)

    def test_uncompressed_parts_still_work(self) -> None:
        self.registry.publish(
            "v1",
            [(p, PART_TYPE, f"golden.qcow2.part-{i:03d}") for i, p in enumerate(self.parts)],
            {k: v for k, v in self.annotations().items() if k not in ("osac.vast.part-size", "osac.vast.full-size")},
        )
        self.assert_pulled(self.pull("v1"))

    def test_bad_zstd_fails_without_publishing(self) -> None:
        broken = b"not a zstd frame at all" * 1000
        self.registry.publish(
            "v1",
            [(zstd(p), PART_ZSTD_TYPE, f"golden.qcow2.part-{i:03d}.zst") for i, p in enumerate(self.parts)]
            + [(broken, PART_ZSTD_TYPE, "golden.qcow2.part-003.zst")],
            self.annotations(**{"osac.vast.part-compression": "zstd"}),
        )
        result = self.pull("v1")
        self.assertNotEqual(result.returncode, 0, "a broken part must fail the pull")
        self.assertFalse(self.final().exists(), "a failed pull published a file")
        self.assertIn("did not decompress", result.stderr)

    def test_stale_name_is_refetched(self) -> None:
        self.registry.publish(
            "v1",
            [(zstd(p), PART_ZSTD_TYPE, f"golden.qcow2.part-{i:03d}.zst") for i, p in enumerate(self.parts)],
            self.annotations(**{"osac.vast.part-compression": "zstd"}),
        )
        self.dest.mkdir(parents=True, exist_ok=True)
        stale = self.dest / "golden.qcow2.part-001.zst"
        stale.write_bytes(b"\0" * len(zstd(self.parts[1])))
        result = self.pull("v1")
        self.assert_pulled(result)
        self.assertNotIn("already present: golden.qcow2.part-001.zst", result.stdout)

    def test_cut_transfer_resumes(self) -> None:
        # quay's pre-signed URL lives 600 s, and a slow link needs longer than
        # that for a multi-GiB part: the connection is closed mid-body. The pull
        # must continue from what it already has, not restart the part.
        self.registry.publish(
            "v1",
            [(zstd(p), PART_ZSTD_TYPE, f"golden.qcow2.part-{i:03d}.zst") for i, p in enumerate(self.parts)],
            self.annotations(**{"osac.vast.part-compression": "zstd"}),
        )
        cut = self.registry.add_blob(zstd(self.parts[1]))
        self.registry.cut_at[cut] = (2, len(zstd(self.parts[1])) // 2)
        self.registry.ranged[cut] = []
        result = self.pull("v1")
        self.assert_pulled(result)
        ranges = self.registry.ranged[cut]
        self.assertTrue(ranges, "the retry did not ask for a Range: it restarted the part")
        self.assertGreater(int(ranges[0].split("-")[0]), 0, "the retry resumed from zero")

    def test_unsafe_layer_title_is_refused(self) -> None:
        # The title becomes a file name under --dest-dir, and the callers run
        # the script as root: a manifest must not be able to write elsewhere.
        self.registry.publish(
            "v1",
            [(zstd(p), PART_ZSTD_TYPE, f"golden.qcow2.part-{i:03d}.zst") for i, p in enumerate(self.parts)]
            + [(b"x", META_TYPE, "../escaped.meta")],
            self.annotations(**{"osac.vast.part-compression": "zstd"}),
        )
        result = self.pull("v1")
        self.assertNotEqual(result.returncode, 0, "a traversing title must fail the pull")
        self.assertIn("not a plain file name", result.stderr)
        self.assertFalse((self.tmp / "escaped.meta").exists(), "the pull wrote outside --dest-dir")
        self.assertFalse(self.final().exists(), "a refused pull published a file")

    def test_missing_meta_is_fetched_when_the_disk_is_present(self) -> None:
        # A run that assembled the disk and then failed on the .meta must not
        # leave the next run stuck on "already present".
        meta = b"license_expires=2027-01-01\n"
        self.registry.publish(
            "v1",
            [(zstd(p), PART_ZSTD_TYPE, f"golden.qcow2.part-{i:03d}.zst") for i, p in enumerate(self.parts)]
            + [(meta, META_TYPE, "golden.qcow2.meta")],
            self.annotations(**{"osac.vast.part-compression": "zstd"}),
        )
        self.dest.mkdir(parents=True, exist_ok=True)
        self.final().write_bytes(self.data)
        result = self.pull("v1")
        self.assert_pulled(result)
        self.assertIn("already present", result.stdout)
        self.assertEqual((self.dest / "golden.qcow2.meta").read_bytes(), meta)

    def test_legacy_single_layer(self) -> None:
        self.registry.publish("old", [(self.data, "application/vnd.osac.vast-golden.qcow2", "golden.qcow2")], {})
        result = self.pull(
            "old",
            "application/vnd.osac.vast-golden.qcow2",
            env={"PULL_SINGLE_MAX": "1", "PULL_WHOLE_TRY_MAX": "0", "PULL_CHUNK_SIZE": str(CHUNK)},
        )
        self.assert_pulled(result)


if __name__ == "__main__":
    if shutil.which("zstd") is None:
        sys.exit("zstd is required for these tests")
    unittest.main(verbosity=2)
