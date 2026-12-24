#!/usr/bin/env python3
"""Unit tests for scripts/publish_release.py and the CI/release workflows.

Stdlib only, zero internet access: all forge interactions run against local
mock HTTP servers on 127.0.0.1.
"""

from __future__ import annotations

import contextlib
import http.server
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "publish_release.py"
WORKFLOW_DIR = ROOT / ".github" / "workflows"
CHECKOUT_PIN = "actions/checkout@34e114876b0b11c390a56381ad16ebd13914f8d5"


def load_publisher():
    spec = importlib.util.spec_from_file_location("publish_release", SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    prev = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    try:
        spec.loader.exec_module(mod)
    finally:
        sys.dont_write_bytecode = prev
    return mod


def run_cli(args, env=None, cwd=ROOT):
    base_env = {
        k: v
        for k, v in os.environ.items()
        if k
        not in (
            "GITHUB_TOKEN",
            "RELEASE_TOKEN",
            "GITHUB_REPOSITORY",
            "GITHUB_SERVER_URL",
            "GITHUB_API_URL",
            "SAPPHIRE_TOKEN",
        )
    }
    if env:
        base_env.update(env)
    return subprocess.run(
        [sys.executable, str(SCRIPT), *args],
        capture_output=True,
        text=True,
        env=base_env,
        cwd=str(cwd),
        timeout=60,
    )


class ForgeState:
    def __init__(self, forge: str) -> None:
        self.forge = forge
        self.lock = threading.Lock()
        self.requests: list[dict] = []
        self.releases: dict[str, dict] = {}
        self.next_release_id = 101 if forge == "github" else 201
        self.next_asset_id = 1000
        self.uploads: list[dict] = []
        self.upload_host: str | None = None

    def release_by_id(self, rel_id: int) -> dict | None:
        for rel in self.releases.values():
            if rel["id"] == rel_id:
                return rel
        return None


def _parse_multipart(body: bytes, boundary: str) -> tuple[str | None, bytes | None, str]:
    delim = b"--" + boundary.encode()
    if not body.rstrip().endswith(delim + b"--"):
        return None, None, "missing closing boundary"
    filename = None
    payload = None
    for part in body.split(delim):
        if b'name="attachment"' not in part:
            continue
        if b"\r\n\r\n" not in part:
            return None, None, "malformed part headers"
        head, data = part.split(b"\r\n\r\n", 1)
        fm = re.search(rb'filename="([^"]*)"', head)
        filename = fm.group(1).decode("utf-8") if fm else None
        if data.endswith(b"\r\n"):
            data = data[:-2]
        payload = data
        break
    if payload is None:
        return None, None, "missing attachment part"
    return filename, payload, ""


def make_handler(state: ForgeState):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"

        def log_message(self, fmt, *args):  # noqa: D401 - silence test server
            pass

        def _record(self, body: bytes = b"") -> None:
            with state.lock:
                state.requests.append(
                    {
                        "method": self.command,
                        "path": self.path,
                        "headers": {k.lower(): v for k, v in self.headers.items()},
                        "body": body,
                    }
                )

        def _read_body(self) -> bytes:
            length = int(self.headers.get("Content-Length") or 0)
            return self.rfile.read(length) if length > 0 else b""

        def _json(self, status: int, payload) -> None:
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _empty(self, status: int) -> None:
            self.send_response(status)
            if status != 204:
                self.send_header("Content-Length", "0")
            self.end_headers()

        def _base_url(self) -> str:
            return f"http://127.0.0.1:{self.server.server_port}"

        def _find_release(self, tag: str) -> dict | None:
            with state.lock:
                rel = state.releases.get(tag)
                return json.loads(json.dumps(rel)) if rel else None

        def do_GET(self):  # noqa: N802
            self._record()
            parsed = urllib.parse.urlsplit(self.path)
            if state.forge == "github":
                m = re.match(r"^/repos/([^/]+/[^/]+)/releases/tags/(.+)$", parsed.path)
            else:
                m = re.match(r"^/api/v1/repos/([^/]+/[^/]+)/releases/tags/(.+)$", parsed.path)
            if m:
                tag = urllib.parse.unquote(m.group(2))
                rel = self._find_release(tag)
                if rel is None:
                    return self._json(404, {"message": "Not Found"})
                return self._json(200, rel)
            return self._json(404, {"message": "unexpected route"})

        def do_POST(self):  # noqa: N802
            body = self._read_body()
            self._record(body)
            parsed = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(parsed.query)
            path = parsed.path

            if state.forge == "github":
                m = re.match(r"^/repos/([^/]+/[^/]+)/releases$", path)
                if m:
                    payload = json.loads(body.decode("utf-8"))
                    with state.lock:
                        rid = state.next_release_id
                        state.next_release_id += 1
                        upload_base = state.upload_host or self._base_url()
                        rel = {
                            "id": rid,
                            "tag_name": payload.get("tag_name"),
                            "name": payload.get("name"),
                            "body": payload.get("body"),
                            "draft": payload.get("draft", False),
                            "prerelease": payload.get("prerelease", False),
                            "assets": [],
                            "upload_url": (
                                f"{upload_base}/uploads/repos/{m.group(1)}"
                                f"/releases/{rid}/assets{{?name,label}}"
                            ),
                        }
                        state.releases[str(payload.get("tag_name"))] = rel
                        return self._json(201, json.loads(json.dumps(rel)))

                m = re.match(r"^/uploads/repos/([^/]+/[^/]+)/releases/(\d+)/assets$", path)
                if m:
                    name = (query.get("name") or [""])[0]
                    with state.lock:
                        rel = state.release_by_id(int(m.group(2)))
                        if rel is None:
                            return self._json(404, {"message": "No release"})
                        aid = state.next_asset_id
                        state.next_asset_id += 1
                        asset = {"id": aid, "name": name, "size": len(body)}
                        rel["assets"].append(asset)
                        state.uploads.append(
                            {
                                "forge": "github",
                                "name": name,
                                "data": body,
                                "boundary": None,
                                "content_type": self.headers.get("Content-Type", ""),
                                "path": self.path,
                            }
                        )
                    return self._json(201, asset)
            else:
                m = re.match(r"^/api/v1/repos/([^/]+/[^/]+)/releases$", path)
                if m:
                    payload = json.loads(body.decode("utf-8"))
                    with state.lock:
                        rid = state.next_release_id
                        state.next_release_id += 1
                        rel = {
                            "id": rid,
                            "tag_name": payload.get("tag_name"),
                            "name": payload.get("name"),
                            "body": payload.get("body"),
                            "draft": payload.get("draft", False),
                            "prerelease": payload.get("prerelease", False),
                            "assets": [],
                        }
                        state.releases[str(payload.get("tag_name"))] = rel
                        return self._json(201, json.loads(json.dumps(rel)))

                m = re.match(r"^/api/v1/repos/([^/]+/[^/]+)/releases/(\d+)/assets$", path)
                if m:
                    ctype = self.headers.get("Content-Type", "")
                    cm = re.match(r'^multipart/form-data;\s*boundary=("?)([^";]+)\1$', ctype)
                    if not cm:
                        return self._json(400, {"message": f"bad content type: {ctype}"})
                    boundary = cm.group(2)
                    filename, payload_data, err = _parse_multipart(body, boundary)
                    if err:
                        return self._json(400, {"message": err})
                    name = (query.get("name") or [""])[0]
                    if not name:
                        name = filename or ""
                    with state.lock:
                        rel = state.release_by_id(int(m.group(2)))
                        if rel is None:
                            return self._json(404, {"message": "No release"})
                        aid = state.next_asset_id
                        state.next_asset_id += 1
                        asset = {"id": aid, "name": name, "size": len(payload_data or b"")}
                        rel["assets"].append(asset)
                        state.uploads.append(
                            {
                                "forge": "gitea",
                                "name": name,
                                "filename": filename,
                                "data": payload_data,
                                "boundary": boundary,
                                "content_type": ctype,
                                "path": self.path,
                            }
                        )
                    return self._json(201, asset)
            return self._json(404, {"message": "unexpected route"})

        def do_PATCH(self):  # noqa: N802
            body = self._read_body()
            self._record(body)
            parsed = urllib.parse.urlsplit(self.path)
            if state.forge == "github":
                m = re.match(r"^/repos/([^/]+/[^/]+)/releases/(\d+)$", parsed.path)
            else:
                m = re.match(r"^/api/v1/repos/([^/]+/[^/]+)/releases/(\d+)$", parsed.path)
            if not m:
                return self._json(404, {"message": "unexpected route"})
            payload = json.loads(body.decode("utf-8"))
            with state.lock:
                rel = state.release_by_id(int(m.group(2)))
                if rel is None:
                    return self._json(404, {"message": "No release"})
                for key in ("name", "body", "draft", "prerelease", "tag_name"):
                    if key in payload:
                        rel[key] = payload[key]
                return self._json(200, json.loads(json.dumps(rel)))

        def do_DELETE(self):  # noqa: N802
            self._record()
            parsed = urllib.parse.urlsplit(self.path)
            if state.forge == "github":
                m = re.match(r"^/repos/([^/]+/[^/]+)/releases/assets/(\d+)$", parsed.path)
                rel_id = None
            else:
                m = re.match(
                    r"^/api/v1/repos/([^/]+/[^/]+)/releases/(\d+)/assets/(\d+)$", parsed.path
                )
                rel_id = int(m.group(2)) if m else None
            if not m:
                return self._json(404, {"message": "unexpected route"})
            aid = int(m.group(3) if rel_id is not None else m.group(2))
            with state.lock:
                targets = [state.release_by_id(rel_id)] if rel_id is not None else list(
                    state.releases.values()
                )
                removed = False
                for rel in targets:
                    if rel is None:
                        continue
                    before = len(rel["assets"])
                    rel["assets"] = [a for a in rel["assets"] if a["id"] != aid]
                    if len(rel["assets"]) != before:
                        removed = True
                if not removed:
                    return self._json(404, {"message": "No asset"})
            return self._empty(204)

    return Handler


@contextlib.contextmanager
def mock_forge(forge: str):
    state = ForgeState(forge)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield state, f"http://127.0.0.1:{server.server_port}"
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)


class ChangelogTests(unittest.TestCase):
    HEAD = (
        "# Changelog\n\n"
        "## [Unreleased]\n\n"
        "## [0.2.0] - 2026-01-01\n"
        "### Added\n"
        "- future thing\n\n"
        "## [0.1.0-rc.1] - 2026-12-01\n"
        "### Added\n"
        "- release candidate thing\n\n"
        "## [0.1.0] - 2026-12-24\n"
        "### Added\n"
        "- first real thing\n"
        "- second real thing\n\n"
        "### Fixed\n"
        "- a bug\n\n"
        "## [0.0.9] - 2026-01-01\n"
        "### Added\n"
        "- ancient thing\n"
    )

    def test_extracts_exact_section_and_stops_at_next_heading(self):
        pub = load_publisher()
        body = pub.extract_changelog_section(self.HEAD, "0.1.0")
        self.assertIsNotNone(body)
        assert body is not None
        self.assertIn("- first real thing", body)
        self.assertIn("- second real thing", body)
        self.assertIn("### Fixed\n- a bug", body)
        self.assertNotIn("ancient thing", body)
        self.assertNotIn("release candidate thing", body)
        self.assertNotIn("future thing", body)
        self.assertFalse(body.startswith("\n"))
        self.assertFalse(body.endswith("\n"))

    def test_does_not_mix_rc_or_unreleased(self):
        pub = load_publisher()
        rc = pub.extract_changelog_section(self.HEAD, "0.1.0-rc.1")
        self.assertIsNotNone(rc)
        assert rc is not None
        self.assertIn("release candidate thing", rc)
        self.assertNotIn("first real thing", rc)
        self.assertNotIn("release candidate", pub.extract_changelog_section(self.HEAD, "0.1.0") or "")
        self.assertEqual(pub.extract_changelog_section(self.HEAD, "Unreleased"), "")
        self.assertIsNone(pub.extract_changelog_section(self.HEAD, "9.9.9"))

    def test_matches_heading_followed_by_space_or_dash_only(self):
        pub = load_publisher()
        text = "## [1.2.3] - 2026-01-01\nbody\n"
        self.assertEqual(pub.extract_changelog_section(text, "1.2.3"), "body")
        text_dash = "## [1.2.3]-2026-01-01\nbody\n"
        self.assertEqual(pub.extract_changelog_section(text_dash, "1.2.3"), "body")
        text_end = "## [1.2.3]\nbody\n"
        self.assertEqual(pub.extract_changelog_section(text_end, "1.2.3"), "body")
        # A heading that continues with something other than space/dash must not match.
        self.assertIsNone(pub.extract_changelog_section("## [1.2.3]x\nbody\n", "1.2.3"))

    def test_build_notes_from_changelog(self):
        pub = load_publisher()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            (tmp_path / "CHANGELOG.md").write_text(self.HEAD, encoding="utf-8")
            asset = tmp_path / "silphroad-linux-x86_64"
            asset.write_bytes(b"\x7fELF")
            body, source = pub.build_release_notes(
                "v0.1.0", [asset], str(tmp_path / "CHANGELOG.md"), None
            )
            self.assertEqual(source, "changelog")
            self.assertTrue(body.startswith("## Silph Road v0.1.0\n"))
            self.assertIn("`silphroad-linux-x86_64`", body)
            self.assertIn("- first real thing", body)
            self.assertNotIn("ancient thing", body)
            self.assertNotIn("future thing", body)

    def test_fallback_when_changelog_missing_or_section_absent(self):
        pub = load_publisher()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            asset = tmp_path / "install.sh"
            asset.write_text("#!/bin/sh\n")
            changelog = tmp_path / "CHANGELOG.md"
            changelog.write_text("## [Unreleased]\n\n## [0.1.0]\nbody\n", encoding="utf-8")
            body, source = pub.build_release_notes("v9.9.9", [asset], str(changelog), None)
            self.assertEqual(source, "git-log")
            self.assertTrue(body.startswith("## Silph Road v9.9.9\n"))

            body2, source2 = pub.build_release_notes(
                "v0.1.0", [asset], str(tmp_path / "does-not-exist.md"), None
            )
            self.assertEqual(source2, "git-log")
            self.assertIn("Silph Road v0.1.0", body2)

    def test_notes_file_overrides(self):
        pub = load_publisher()
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            asset = tmp_path / "a.txt"
            asset.write_text("x")
            notes = tmp_path / "notes.md"
            notes.write_text("Custom release notes.\n", encoding="utf-8")
            changelog = tmp_path / "CHANGELOG.md"
            changelog.write_text(self.HEAD, encoding="utf-8")
            body, source = pub.build_release_notes(
                "v0.1.0", [asset], str(changelog), str(notes)
            )
            self.assertEqual(source, "notes-file")
            self.assertIn("Custom release notes.", body)
            self.assertNotIn("first real thing", body)

    def test_extraction_from_repo_changelog(self):
        pub = load_publisher()
        text = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
        version = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
        section = pub.extract_changelog_section(text, version)
        self.assertTrue(section)
        notes = text.split(f"\n## [{version}]", 1)[1].split("\n", 1)[1]
        self.assertEqual(section, notes.split("\n## ", 1)[0].strip())


class ValidationAndDryRunTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.asset = self.tmp / "silphroad-linux-x86_64"
        self.asset.write_bytes(b"\x7fELF\x00binary\r\n")
        self.text_asset = self.tmp / "SHA256SUMS"
        self.text_asset.write_text("deadbeef  silphroad-linux-x86_64\n")

    def tearDown(self):
        self._tmp.cleanup()

    def test_dry_run_without_token_network_or_repo(self):
        r = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.1.0",
                "--changelog",
                str(ROOT / "CHANGELOG.md"),
                "--server-url",
                "https://github.com",
                str(self.asset),
                str(self.text_asset),
            ],
            cwd=self.tmp,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("forge=github", r.stdout)
        self.assertIn("tag=v0.1.0", r.stdout)
        self.assertIn("prerelease=False", r.stdout)
        self.assertIn("notes-source=changelog", r.stdout)
        self.assertIn("asset:", r.stdout)
        self.assertIn("silphroad-linux-x86_64", r.stdout)

    def test_dry_run_gitea_and_prerelease_autodetect(self):
        r = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.2.0-rc.1",
                "--server-url",
                "https://git.thesparkcloud.net",
                "--repo",
                "owner/repo",
                str(self.asset),
            ],
            cwd=self.tmp,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("forge=gitea", r.stdout)
        self.assertIn("prerelease=True", r.stdout)
        self.assertIn("notes-source=git-log", r.stdout)

    def test_dry_run_rejects_missing_asset(self):
        r = run_cli(["--dry-run", "--tag", "v0.1.0", str(self.tmp / "nope.bin")], cwd=self.tmp)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("asset", r.stderr.lower())

    def test_dry_run_rejects_directory_asset(self):
        d = self.tmp / "subdir"
        d.mkdir()
        r = run_cli(["--dry-run", "--tag", "v0.1.0", str(d)], cwd=self.tmp)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("regular file", r.stderr)

    def test_rejects_invalid_asset_filenames(self):
        for bad_char in ('"', "\n"):
            bad = self.tmp / f'bad{bad_char}name.bin'
            try:
                bad.write_bytes(b"x")
            except OSError:
                self.skipTest("filesystem does not allow the test filename")
            r = run_cli(["--dry-run", "--tag", "v0.1.0", str(bad)], cwd=self.tmp)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("invalid character", r.stderr)

    def test_rejects_duplicate_asset_names(self):
        other = self.tmp / "sub"
        other.mkdir()
        dup = other / self.asset.name
        dup.write_bytes(b"other")
        r = run_cli(
            ["--dry-run", "--tag", "v0.1.0", str(self.asset), str(dup)], cwd=self.tmp
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("duplicate", r.stderr)

    def test_rejects_missing_notes_file(self):
        r = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.1.0",
                "--notes-file",
                str(self.tmp / "missing.md"),
                str(self.asset),
            ],
            cwd=self.tmp,
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("notes file", r.stderr)

    def test_notes_file_dry_run_source(self):
        notes = self.tmp / "notes.md"
        notes.write_text("hello\n")
        r = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.1.0",
                "--notes-file",
                str(notes),
                str(self.asset),
            ],
            cwd=self.tmp,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("notes-source=notes-file", r.stdout)

    def test_rejects_leading_dash_tag_and_backslash_filename_and_bad_repo(self):
        pub = load_publisher()
        r_tag = run_cli(["--dry-run", "--tag=-v0.1.0", str(self.asset)], cwd=self.tmp)
        self.assertNotEqual(r_tag.returncode, 0)
        self.assertIn("must not start with '-'", r_tag.stderr)

        bad_file = self.tmp / "bad\\name.bin"
        bad_file.write_bytes(b"x")
        r_bs = run_cli(["--dry-run", "--tag", "v0.1.0", str(bad_file)], cwd=self.tmp)
        self.assertNotEqual(r_bs.returncode, 0)
        self.assertIn("invalid character", r_bs.stderr)

        with self.assertRaises(pub.PublishError):
            pub.validate_repo("../evil")
        with self.assertRaises(pub.PublishError):
            pub.validate_repo("owner/..")

    def test_gitea_patch_null_assets_still_deletes_stale_assets(self):
        pub = load_publisher()
        client = pub.ForgeClient(
            "http://127.0.0.1:1",
            "sky/silphroad",
            "tok",
            is_github=False,
            allow_insecure_local=True,
        )
        existing = {
            "id": 7,
            "tag_name": "v0.1.0",
            "assets": [{"id": 99, "name": "silphroad-linux-x86_64"}],
        }
        client.get_release_by_tag = lambda tag: dict(existing)
        client._req = lambda method, url, data=None, content_type="application/json", allow_404=False: (
            200,
            {"id": 7, "tag_name": "v0.1.0", "assets": None},
        )
        rel, needs_publish = client.ensure_release("v0.1.0", "Silph Road v0.1.0", "notes", False)
        self.assertFalse(needs_publish)
        self.assertEqual(rel["assets"], existing["assets"])

    def test_rejects_non_github_api_url_host(self):
        r = run_cli(
            ["--dry-run", "--tag", "v0.1.0", "--server-url", "https://github.com", str(self.asset)],
            env={"GITHUB_API_URL": "https://evil.example.com"},
            cwd=self.tmp,
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("non-github", r.stderr.lower())

    def test_safe_redirect_handler_blocks_mutating_and_downgrade_redirects(self):
        pub = load_publisher()
        handler = pub.SafeRedirectHandler(allow_insecure_local=False)
        post_req = urllib.request.Request("https://api.github.com/repos/a/b/releases", method="POST")
        with self.assertRaises(pub.PublishError):
            handler.redirect_request(post_req, None, 307, "Temporary Redirect", {}, "https://api.github.com/other")
        get_req = urllib.request.Request("https://api.github.com/repos/a/b/releases", method="GET")
        with self.assertRaises(pub.PublishError):
            handler.redirect_request(get_req, None, 302, "Found", {}, "http://api.github.com/insecure")
        get_req.add_header("Authorization", "Bearer topsecret")
        redir = handler.redirect_request(get_req, None, 302, "Found", {}, "https://cdn.example.com/file")
        self.assertIsNotNone(redir)
        self.assertFalse(redir.has_header("Authorization"))

    def test_https_enforced_for_remote_server(self):
        r = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.1.0",
                "--server-url",
                "http://example.com",
                str(self.asset),
            ],
            cwd=self.tmp,
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("https", r.stderr.lower())

    def test_http_localhost_requires_opt_in(self):
        r = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.1.0",
                "--server-url",
                "http://127.0.0.1:8080",
                str(self.asset),
            ],
            cwd=self.tmp,
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("https", r.stderr.lower())

        r2 = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.1.0",
                "--server-url",
                "http://127.0.0.1:8080",
                "--allow-insecure-local",
                str(self.asset),
            ],
            cwd=self.tmp,
        )
        self.assertEqual(r2.returncode, 0, r2.stderr)

        r3 = run_cli(
            [
                "--dry-run",
                "--tag",
                "v0.1.0",
                "--server-url",
                "http://localhost:8080",
                "--allow-insecure-local",
                str(self.asset),
            ],
            cwd=self.tmp,
        )
        self.assertEqual(r3.returncode, 0, r3.stderr)

    def test_https_enforced_for_github_api_url(self):
        r = run_cli(
            ["--dry-run", "--tag", "v0.1.0", str(self.asset)],
            env={"GITHUB_API_URL": "http://api.example.com"},
            cwd=self.tmp,
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("https", r.stderr.lower())

    def test_missing_token_rejected_when_not_dry_run(self):
        with mock_forge("gitea") as (_state, base):
            r = run_cli(
                [
                    "--tag",
                    "v0.1.0",
                    "--server-url",
                    base,
                    "--repo",
                    "owner/repo",
                    "--allow-insecure-local",
                    str(self.asset),
                ],
                cwd=self.tmp,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("token", r.stderr.lower())


class GitHubPublishTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.binary = bytes(range(256)) + b"\x00\xff\r\n--boundary--\r\n" + bytes(range(255, -1, -1))
        self.bin_path = self.tmp / "silphroad-linux-x86_64"
        self.bin_path.write_bytes(self.binary)
        self.text_path = self.tmp / "SHA256SUMS"
        self.text_path.write_text("deadbeef  silphroad-linux-x86_64\n")

    def tearDown(self):
        self._tmp.cleanup()

    def _args(self, tag="v0.1.0"):
        return [
            "--tag",
            tag,
            "--title",
            f"Silph Road {tag}",
            "--changelog",
            str(ROOT / "CHANGELOG.md"),
            "--server-url",
            "https://github.com",
            "--repo",
            "owner/repo",
            "--token",
            "gh-test-token",
            "--allow-insecure-local",
            str(self.bin_path),
            str(self.text_path),
        ]

    def test_create_upload_then_update_with_stale_asset_replacement(self):
        with mock_forge("github") as (state, base):
            r = run_cli(self._args(), env={"GITHUB_API_URL": base}, cwd=self.tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("Created draft release", r.stdout)
            self.assertIn("Published release id=101", r.stdout)

            creates = [q for q in state.requests if q["method"] == "POST" and q["path"] == "/repos/owner/repo/releases"]
            self.assertEqual(len(creates), 1)
            payload = json.loads(creates[0]["body"].decode("utf-8"))
            self.assertEqual(payload["tag_name"], "v0.1.0")
            self.assertEqual(payload["name"], "Silph Road v0.1.0")
            self.assertFalse(payload["prerelease"])
            self.assertTrue(payload["draft"], "new release must be created as draft until assets upload")
            self.assertFalse(state.releases["v0.1.0"]["draft"], "release must be published after assets upload")
            self.assertIn("WireGuard", payload["body"])
            self.assertIn("`silphroad-linux-x86_64`", payload["body"])
            self.assertNotIn("Unreleased", payload["body"])

            self.assertEqual(len(state.uploads), 2)
            by_name = {u["name"]: u for u in state.uploads}
            self.assertEqual(by_name["silphroad-linux-x86_64"]["data"], self.binary)
            self.assertEqual(by_name["SHA256SUMS"]["data"], self.text_path.read_bytes())
            for u in state.uploads:
                path = urllib.parse.urlsplit(u["path"])
                self.assertTrue(path.path.startswith("/uploads/repos/owner/repo/releases/101/assets"))
                self.assertIn(f"name={u['name']}", u["path"])

            for req in state.requests:
                self.assertEqual(req["headers"].get("authorization"), "Bearer gh-test-token")
                self.assertEqual(req["headers"].get("x-github-api-version"), "2022-11-28")

            # Re-running updates the existing release and replaces stale assets.
            first_assets = list(state.releases["v0.1.0"]["assets"])
            r2 = run_cli(self._args(), env={"GITHUB_API_URL": base}, cwd=self.tmp)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("Updated existing release", r2.stdout)

            creates = [q for q in state.requests if q["method"] == "POST" and q["path"] == "/repos/owner/repo/releases"]
            self.assertEqual(len(creates), 1)
            patches = [q for q in state.requests if q["method"] == "PATCH"]
            self.assertEqual(len(patches), 2)
            self.assertEqual(patches[0]["path"], "/repos/owner/repo/releases/101")
            patch_payload = json.loads(patches[0]["body"].decode("utf-8"))
            self.assertEqual(patch_payload["name"], "Silph Road v0.1.0")
            self.assertIn("WireGuard", patch_payload["body"])

            deletes = [q for q in state.requests if q["method"] == "DELETE"]
            self.assertEqual(len(deletes), 2)
            for asset in first_assets:
                self.assertIn(
                    f"/repos/owner/repo/releases/assets/{asset['id']}",
                    [urllib.parse.urlsplit(q["path"]).path for q in deletes],
                )
            self.assertEqual(len(state.uploads), 4)
            self.assertEqual(len(state.releases["v0.1.0"]["assets"]), 2)
            self.assertEqual(
                {a["id"] for a in state.releases["v0.1.0"]["assets"]}.isdisjoint(
                    {a["id"] for a in first_assets}
                ),
                True,
            )

    def test_prerelease_auto_for_dashed_tag(self):
        with mock_forge("github") as (state, base):
            r = run_cli(self._args("v0.2.0-rc.1"), env={"GITHUB_API_URL": base}, cwd=self.tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            rel = state.releases["v0.2.0-rc.1"]
            self.assertTrue(rel["prerelease"])

    def test_prerelease_flag_explicit(self):
        with mock_forge("github") as (state, base):
            args = ["--prerelease", *self._args("v0.3.0")]
            r = run_cli(args, env={"GITHUB_API_URL": base}, cwd=self.tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue(state.releases["v0.3.0"]["prerelease"])

    def test_rejects_insecure_upload_url(self):
        with mock_forge("github") as (state, base):
            state.upload_host = "http://example.com"
            r = run_cli(self._args(), env={"GITHUB_API_URL": base}, cwd=self.tmp)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("https", r.stderr.lower())
            self.assertEqual(state.uploads, [])


class GiteaPublishTests(unittest.TestCase):
    OLD_FIXED_BOUNDARY = b"----SapphireReleaseUploadBoundary7MA4YWxkTrZu0gW"

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.binary = (
            bytes(range(256))
            + self.OLD_FIXED_BOUNDARY
            + b"\r\n--\r\n"
            + b"\xff\x00\xfe\x01" * 64
        )
        self.bin_path = self.tmp / "silphroad-linux-arm64"
        self.bin_path.write_bytes(self.binary)
        self.text_path = self.tmp / "version.json"
        self.text_path.write_text('{"semver":"0.1.0"}\n')

    def tearDown(self):
        self._tmp.cleanup()

    def _args(self, base):
        return [
            "--tag",
            "v0.1.0",
            "--title",
            "Silph Road v0.1.0",
            "--changelog",
            str(ROOT / "CHANGELOG.md"),
            "--server-url",
            base,
            "--repo",
            "owner/repo",
            "--token",
            "gitea-test-token",
            "--allow-insecure-local",
            str(self.bin_path),
            str(self.text_path),
        ]

    def test_create_upload_binary_with_random_boundary_then_update(self):
        with mock_forge("gitea") as (state, base):
            r = run_cli(self._args(base), cwd=self.tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("Created draft release", r.stdout)
            self.assertIn("Published release id=201", r.stdout)

            creates = [
                q
                for q in state.requests
                if q["method"] == "POST" and q["path"] == "/api/v1/repos/owner/repo/releases"
            ]
            self.assertEqual(len(creates), 1)
            payload = json.loads(creates[0]["body"].decode("utf-8"))
            self.assertEqual(payload["tag_name"], "v0.1.0")
            self.assertTrue(payload["draft"], "new Gitea release must start as draft until assets upload")
            self.assertFalse(state.releases["v0.1.0"]["draft"])
            self.assertIn("WireGuard", payload["body"])

            self.assertEqual(len(state.uploads), 2)
            by_name = {u["name"]: u for u in state.uploads}
            self.assertEqual(by_name["silphroad-linux-arm64"]["data"], self.binary)
            self.assertEqual(by_name["version.json"]["data"], self.text_path.read_bytes())
            self.assertEqual(by_name["silphroad-linux-arm64"]["filename"], "silphroad-linux-arm64")

            boundaries = set()
            for u in state.uploads:
                self.assertIsNotNone(u["boundary"])
                self.assertRegex(
                    u["boundary"], r"^----SilphRoadReleaseBoundary[0-9a-f]{32}$"
                )
                self.assertNotIn(self.OLD_FIXED_BOUNDARY.decode(), u["boundary"])
                self.assertIn(f"boundary={u['boundary']}", u["content_type"])
                path = urllib.parse.urlsplit(u["path"])
                self.assertEqual(path.path, "/api/v1/repos/owner/repo/releases/201/assets")
                self.assertEqual(urllib.parse.parse_qs(path.query)["name"], [u["name"]])
                boundaries.add(u["boundary"])
            self.assertEqual(len(boundaries), 2, "boundary must be random per upload")

            for req in state.requests:
                self.assertEqual(req["headers"].get("authorization"), "token gitea-test-token")

            first_assets = list(state.releases["v0.1.0"]["assets"])
            r2 = run_cli(self._args(base), cwd=self.tmp)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("Updated existing release", r2.stdout)

            patches = [q for q in state.requests if q["method"] == "PATCH"]
            self.assertEqual(len(patches), 2)
            self.assertEqual(
                patches[0]["path"], "/api/v1/repos/owner/repo/releases/201"
            )
            self.assertEqual(
                patches[1]["path"], "/api/v1/repos/owner/repo/releases/201"
            )
            deletes = [q for q in state.requests if q["method"] == "DELETE"]
            self.assertEqual(len(deletes), 2)
            delete_paths = {urllib.parse.urlsplit(q["path"]).path for q in deletes}
            for asset in first_assets:
                self.assertIn(
                    f"/api/v1/repos/owner/repo/releases/201/assets/{asset['id']}",
                    delete_paths,
                )
            self.assertEqual(len(state.uploads), 4)
            self.assertEqual(len(state.releases["v0.1.0"]["assets"]), 2)
            self.assertEqual(
                [u["data"] for u in state.uploads[2:]],
                [u["data"] for u in state.uploads[:2]],
            )


class WorkflowTests(unittest.TestCase):
    def _load(self, name: str) -> tuple[str, dict | None]:
        path = WORKFLOW_DIR / name
        self.assertTrue(path.is_file(), f"missing workflow: {path}")
        text = path.read_text(encoding="utf-8")
        try:
            import yaml  # type: ignore
        except ImportError:
            return text, None
        return text, yaml.safe_load(text)

    @staticmethod
    def _on(doc: dict) -> dict:
        # PyYAML (YAML 1.1) parses the bare key `on` as boolean True.
        return doc.get("on") or doc.get(True) or {}

    def test_checkout_pin_and_no_foreign_actions_or_secrets(self):
        for name in ("ci.yml", "release.yml"):
            text, _doc = self._load(name)
            uses = re.findall(r"^\s*uses:\s*(\S+)", text, flags=re.MULTILINE)
            self.assertTrue(uses, f"{name} has no uses: entries")
            for use in uses:
                self.assertEqual(
                    use,
                    CHECKOUT_PIN,
                    f"{name} uses an unexpected action: {use}",
                )
            self.assertIn("# v4", text)
            self.assertIn("persist-credentials: false", text)
            for pattern in ("ghp_", "gho_", "ghs_", "github_pat_", "glpat-"):
                self.assertNotIn(pattern, text, f"{name} contains a hardcoded token")
            secret_refs = set(re.findall(r"secrets\.([A-Za-z0-9_]+)", text))
            self.assertLessEqual(
                secret_refs,
                {"SAPPHIRE_TOKEN", "RELEASE_TOKEN"},
                f"{name} references unexpected secrets: {secret_refs}",
            )

    def test_ci_workflow_contract(self):
        text, doc = self._load("ci.yml")
        if doc is not None:
            on = self._on(doc)
            self.assertIn("push", on)
            self.assertIn("pull_request", on)
            self.assertIn("workflow_dispatch", on)
            self.assertEqual(on["push"]["branches"], ["main"])
            self.assertEqual(on["pull_request"]["branches"], ["main"])
            inputs = on["workflow_dispatch"].get("inputs") or {}
            self.assertIn("sapphire_version", inputs)
            self.assertEqual(inputs["sapphire_version"].get("default"), "latest")
            self.assertEqual(doc.get("permissions"), {"contents": "read"})
            self.assertTrue(doc.get("concurrency", {}).get("cancel-in-progress"))
        for snippet in (
            CHECKOUT_PIN,
            "apt-get",
            "pacman",
            "qemu-user",
            "scripts/fetch_sapphire.py",
            "--github-env",
            "SAPPHIRE_TOKEN",
            "GITHUB_TOKEN: ${{ github.token }}",
            "GITHUB_SERVER_URL: ${{ github.server_url }}",
            "make all",
            "make check",
            "make test",
            "make dashboard-test",
            "make ci-test",
            "ARCH=aarch64 make build/tests node",
            "qemu-aarch64 ./build/tests",
            "qemu-aarch64 ./build/silphroad version",
            "make release-artifacts-all",
            "sha256sum --check SHA256SUMS",
            "scripts/publish_release.py --dry-run",
            "dist/silphroad-linux-x86_64",
            "dist/silphroad-linux-arm64",
            "dist/dashboard-linux-x86_64",
            "dist/install.sh",
            "dist/version.json",
            "dist/SHA256SUMS",
            "permissions:",
            "contents: read",
            "cancel-in-progress: true",
        ):
            self.assertIn(snippet, text, f"ci.yml missing: {snippet}")

    def test_release_workflow_contract(self):
        text, doc = self._load("release.yml")
        if doc is not None:
            on = self._on(doc)
            self.assertIn("push", on)
            self.assertIn("workflow_dispatch", on)
            self.assertEqual(on["push"]["tags"], ["v*"])
            inputs = on["workflow_dispatch"].get("inputs") or {}
            self.assertIn("tag", inputs)
            self.assertTrue(inputs["tag"].get("required"))
            self.assertIn("sapphire_version", inputs)
            self.assertEqual(inputs["sapphire_version"].get("default"), "latest")
            self.assertEqual(doc.get("permissions"), {"contents": "read"})
            jobs = doc.get("jobs") or {}
            self.assertTrue(
                any(j.get("permissions") == {"contents": "write"} for j in jobs.values()),
                "release job must declare contents: write",
            )
            conc = doc.get("concurrency", {})
            self.assertTrue(str(conc.get("group", "")).startswith("release-"))
            self.assertFalse(conc.get("cancel-in-progress"))
            env = doc.get("env") or {}
            self.assertIn("TAG", env)
        for snippet in (
            CHECKOUT_PIN,
            "v[0-9]+\\.[0-9]+\\.[0-9]+",
            "ref: refs/tags/${{ env.TAG }}",
            "fetch-depth: 0",
            "persist-credentials: false",
            "git rev-parse HEAD",
            "git rev-parse \"$GITHUB_SHA^{commit}\"",
            "VERSION",
            "CHANGELOG.md",
            "scripts/fetch_sapphire.py",
            "--github-env",
            "make all check test dashboard-test ci-test",
            "ARCH=aarch64 make build/tests node",
            "qemu-aarch64 ./build/tests",
            "make release-artifacts-all",
            "sha256sum --check SHA256SUMS",
            "dist/version.json",
            "linux_x86_64",
            "linux_arm64",
            "dashboard_linux_x86_64",
            "-dirty",
            "scripts/publish_release.py",
            "--changelog CHANGELOG.md",
            "RELEASE_TOKEN",
            "GITHUB_SERVER_URL: ${{ github.server_url }}",
            "GITHUB_API_URL: ${{ github.api_url }}",
            "GITHUB_REPOSITORY: ${{ github.repository }}",
            "permissions:",
            "contents: write",
            "cancel-in-progress: false",
            "dist/silphroad-linux-x86_64",
            "dist/silphroad-linux-arm64",
            "dist/dashboard-linux-x86_64",
            "dist/install.sh",
            "dist/version.json",
            "dist/SHA256SUMS",
        ):
            self.assertIn(snippet, text, f"release.yml missing: {snippet}")

    def test_workflow_shell_blocks_have_valid_syntax(self):
        _, doc = self._load("ci.yml")
        if doc is None:
            self.skipTest("PyYAML not installed")
        for name in ("ci.yml", "release.yml"):
            _, doc = self._load(name)
            assert doc is not None
            for job in (doc.get("jobs") or {}).values():
                for step in job.get("steps") or []:
                    run = step.get("run")
                    if not run:
                        continue
                    proc = subprocess.run(
                        ["bash", "-n"], input=run, text=True, capture_output=True
                    )
                    self.assertEqual(
                        proc.returncode,
                        0,
                        f"{name} step {step.get('name')!r} has invalid shell syntax: {proc.stderr}",
                    )


if __name__ == "__main__":
    unittest.main()
