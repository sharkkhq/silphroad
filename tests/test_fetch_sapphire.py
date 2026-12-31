import hashlib
import io
import json
import os
import platform
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
FETCH_SCRIPT = REPO_ROOT / "scripts" / "fetch_sapphire.py"

REQUIRED_STDLIB = (
    "std/crypto/noise_ikpsk2.asm",
    "std/net/stun.asm",
    "std/os/tun.asm",
    "std/net/udp.asm",
)


def host_arch() -> str:
    m = platform.machine().lower()
    if m in ("x86_64", "amd64"):
        return "x86_64"
    if m in ("aarch64", "arm64"):
        return "aarch64"
    raise RuntimeError(f"unsupported arch: {m}")


def build_tarball(
    top_dir: str,
    *,
    include_stdlib: tuple[str, ...] = REQUIRED_STDLIB,
    extra_entries: list[tuple[str, bytes, int, str]] | None = None,
) -> bytes:
    """Create a .tar.gz archive in memory.

    extra_entries: list of (tar_path, data, mode, kind) where kind is 'file' or 'symlink'.
    """
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for rel, data, mode in [
            (f"{top_dir}/bin/sapphire", b"#!/bin/sh\nexit 0\n", 0o755),
            (f"{top_dir}/bin/hydro", b"#!/bin/sh\nexit 0\n", 0o755),
        ]:
            info = tarfile.TarInfo(name=rel)
            info.size = len(data)
            info.mode = mode
            tf.addfile(info, io.BytesIO(data))

        for rel in include_stdlib:
            data = f"// mock {rel}\n".encode("utf-8")
            info = tarfile.TarInfo(name=f"{top_dir}/{rel}")
            info.size = len(data)
            info.mode = 0o644
            tf.addfile(info, io.BytesIO(data))

        for path, data, mode, kind in extra_entries or []:
            info = tarfile.TarInfo(name=path)
            if kind == "symlink":
                info.type = tarfile.SYMTYPE
                info.linkname = data.decode("utf-8")
                tf.addfile(info)
            elif kind == "hardlink":
                info.type = tarfile.LNKTYPE
                info.linkname = data.decode("utf-8")
                tf.addfile(info)
            else:
                info.size = len(data)
                info.mode = mode
                tf.addfile(info, io.BytesIO(data))

    return buf.getvalue()


class MockForgeServer:
    def __init__(self, routes: dict[str, tuple[int, str, bytes]]):
        self.routes = routes
        self.requests: list[tuple[str, dict[str, str]]] = []
        server_ref = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                server_ref.requests.append((self.path, hdrs))
                entry = server_ref.routes.get(self.path)
                if entry is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                status, content_type, body = entry
                self.send_response(status)
                if status in (301, 302, 307, 308):
                    self.send_header("Location", content_type)
                    self.end_headers()
                    return
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format, *args):
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, exc_type, exc, tb):
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=5)


def run_fetch(args: list[str], env_overrides: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": os.environ.get("HOME", "/tmp"),
    }
    if env_overrides:
        env.update(env_overrides)
    return subprocess.run(
        [sys.executable, str(FETCH_SCRIPT), *args],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )


class TestFetchSapphire(unittest.TestCase):
    def setUp(self):
        self.arch = host_arch()
        self.tmp = tempfile.TemporaryDirectory()
        self.tmp_path = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def _make_release_routes(
        self,
        *,
        api_prefix: str,
        tag: str,
        tarball_bytes: bytes,
        sums_override: str | None = None,
        dl_base_override: str | None = None,
    ) -> tuple[dict[str, tuple[int, str, bytes]], str]:
        tar_name = f"sapphire-{tag}-linux-{self.arch}.tar.gz"
        digest = hashlib.sha256(tarball_bytes).hexdigest()
        sums_body = (sums_override if sums_override is not None else f"{digest}  {tar_name}\n").encode("utf-8")
        routes: dict[str, tuple[int, str, bytes]] = {
            f"/dl/{tar_name}": (200, "application/gzip", tarball_bytes),
            "/dl/SHA256SUMS": (200, "text/plain", sums_body),
        }
        return routes, tar_name

    def test_github_release_download_and_github_env(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(top_dir)
        routes, tar_name = self._make_release_routes(api_prefix="", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "toolchain"
            # Pre-populate stale file to confirm atomic replacement cleans old contents.
            out_dir.mkdir()
            (out_dir / "stale.txt").write_text("old", encoding="utf-8")
            gh_env_file = self.tmp_path / "github_env"

            res = run_fetch(
                [
                    "--out",
                    str(out_dir),
                    "--server-url",
                    srv.base_url,
                    "--allow-insecure-local",
                    "--github-env",
                ],
                env_overrides={
                    "GITHUB_SERVER_URL": srv.base_url,
                    "GITHUB_API_URL": srv.base_url,
                    "GITHUB_ENV": str(gh_env_file),
                },
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertEqual(res.stdout.strip(), str(out_dir.resolve()))
            self.assertTrue((out_dir / "bin" / "sapphire").is_file())
            self.assertTrue(os.access(out_dir / "bin" / "sapphire", os.X_OK))
            self.assertTrue((out_dir / "bin" / "hydro").is_file())
            for rel in REQUIRED_STDLIB:
                self.assertTrue((out_dir / rel).is_file(), msg=f"missing {rel}")
            self.assertFalse((out_dir / "stale.txt").exists())
            self.assertEqual(
                gh_env_file.read_text(encoding="utf-8").strip(),
                f"SAPPHIRE_ROOT={out_dir.resolve()}",
            )

    def test_gitea_release_download(self):
        tag = "v0.30.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(top_dir)
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "gitea-toolchain"
            res = run_fetch(
                [
                    "--out",
                    str(out_dir),
                    "--server-url",
                    srv.base_url,
                    "--allow-insecure-local",
                ]
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertEqual(res.stdout.strip(), str(out_dir.resolve()))
            self.assertTrue((out_dir / "bin" / "sapphire").is_file())
            self.assertTrue((out_dir / "std" / "crypto" / "noise_ikpsk2.asm").is_file())

    def test_rejects_mismatched_sha256(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(top_dir)
        tar_name = f"sapphire-{tag}-linux-{self.arch}.tar.gz"
        bad_sums = f"{'0' * 64}  {tar_name}\n"
        routes, _ = self._make_release_routes(
            api_prefix="/api/v1",
            tag=tag,
            tarball_bytes=tar_bytes,
            sums_override=bad_sums,
        )

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "bad-sha"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("checksum mismatch", res.stderr.lower())
            self.assertFalse(out_dir.exists())

    def test_rejects_path_traversal_tarball(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(
            top_dir,
            extra_entries=[("../escape.txt", b"pwned", 0o644, "file")],
        )
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "traversal"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("path traversal", res.stderr.lower())
            self.assertFalse(out_dir.exists())
            self.assertFalse((self.tmp_path / "escape.txt").exists())

    def test_rejects_symlink_tarball(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(
            top_dir,
            extra_entries=[(f"{top_dir}/evil_link", b"/etc/passwd", 0o777, "symlink")],
        )
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "symlink"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("unsafe symlink", res.stderr.lower())
            self.assertFalse(out_dir.exists())

    def test_rejects_escaping_relative_symlink_tarball(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(
            top_dir,
            extra_entries=[(f"{top_dir}/std/escape_link", b"../../../etc/passwd", 0o777, "symlink")],
        )
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "escape-symlink"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("escaping staging root", res.stderr.lower())
            self.assertFalse(out_dir.exists())

    def test_rejects_hardlink_tarball(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(
            top_dir,
            extra_entries=[(f"{top_dir}/evil_hardlink", f"{top_dir}/bin/sapphire".encode("utf-8"), 0o644, "hardlink")],
        )
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "hardlink"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("unsupported tar member", res.stderr.lower())
            self.assertFalse(out_dir.exists())

    def test_accepts_safe_relative_symlink_tarball(self):
        tag = "v2.0.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        hydro_stdlib = (
            "std/crypto/noise_ikpsk2.hydro",
            "std/net/stun.hydro",
            "std/os/tun.asm",
            "std/net/udp.hydro",
        )
        tar_bytes = build_tarball(
            top_dir,
            include_stdlib=hydro_stdlib,
            extra_entries=[
                (f"{top_dir}/std/math/math3d.hydro", b"// math3d\n", 0o644, "file"),
                (f"{top_dir}/std/math/math3d_abisysv_x64.hydro", b"math3d.hydro", 0o777, "symlink"),
            ],
        )
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "safe-symlink"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            link_path = out_dir / "std" / "math" / "math3d_abisysv_x64.hydro"
            self.assertTrue(link_path.is_symlink())
            self.assertEqual(link_path.read_text(encoding="utf-8"), "// math3d\n")

    def test_rejects_non_https_without_allow_insecure_local(self):
        out_dir = self.tmp_path / "no-https"
        res = run_fetch(["--out", str(out_dir), "--server-url", "http://127.0.0.1:1"])
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("non-https", res.stderr.lower())
        self.assertFalse(out_dir.exists())

    def test_rejects_non_local_http_asset_url_even_with_allow_insecure_local(self):
        tag = "v0.29.0"
        tar_name = f"sapphire-{tag}-linux-{self.arch}.tar.gz"
        with MockForgeServer({}) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"http://example.com/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": "http://example.com/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            out_dir = self.tmp_path / "bad-asset-url"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("non-https", res.stderr.lower())

    def test_rejects_missing_stdlib_strict_and_explicit_tag(self):
        tag = "v0.28.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        partial_stdlib = tuple(p for p in REQUIRED_STDLIB if p != "std/crypto/noise_ikpsk2.asm")
        tar_bytes = build_tarball(top_dir, include_stdlib=partial_stdlib)
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)
            srv.routes[f"/api/v1/repos/sharkkhq/sapphire/releases/tags/{tag}"] = (
                200,
                "application/json",
                rel_json,
            )

            out_default = self.tmp_path / "default-strict"
            res_default = run_fetch(
                [
                    "--out",
                    str(out_default),
                    "--server-url",
                    srv.base_url,
                    "--allow-insecure-local",
                ]
            )
            self.assertNotEqual(res_default.returncode, 0)
            self.assertIn("std/crypto/noise_ikpsk2.asm", res_default.stderr)
            self.assertFalse(out_default.exists())

            out_strict = self.tmp_path / "strict"
            res_strict = run_fetch(
                [
                    "--out",
                    str(out_strict),
                    "--server-url",
                    srv.base_url,
                    "--allow-main-fallback",
                    "--strict-release",
                    "--allow-insecure-local",
                ]
            )
            self.assertNotEqual(res_strict.returncode, 0)
            self.assertIn("std/crypto/noise_ikpsk2.asm", res_strict.stderr)
            self.assertFalse(out_strict.exists())

            out_explicit = self.tmp_path / "explicit"
            res_explicit = run_fetch(
                [
                    "--out",
                    str(out_explicit),
                    "--version",
                    tag,
                    "--server-url",
                    srv.base_url,
                    "--allow-main-fallback",
                    "--allow-insecure-local",
                ]
            )
            self.assertNotEqual(res_explicit.returncode, 0)
            self.assertIn("std/crypto/noise_ikpsk2.asm", res_explicit.stderr)
            self.assertFalse(out_explicit.exists())

    def test_token_non_leakage_and_cross_origin_redirect(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(top_dir)
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        # Second server acts as an external CDN/asset host; redirected requests MUST NOT carry Authorization.
        with MockForgeServer(routes) as cdn_srv, MockForgeServer({}) as forge_srv:
            forge_srv.routes[f"/dl/{tar_name}"] = (302, f"{cdn_srv.base_url}/dl/{tar_name}", b"")
            forge_srv.routes["/dl/SHA256SUMS"] = (302, f"{cdn_srv.base_url}/dl/SHA256SUMS", b"")
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{forge_srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{forge_srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            forge_srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)

            # Positive control: SAPPHIRE_TOKEN is sent to forge_srv, but stripped on redirect to cdn_srv.
            out_dir = self.tmp_path / "redirect-test"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", forge_srv.base_url, "--allow-insecure-local"],
                env_overrides={"SAPPHIRE_TOKEN": "tok_secret_123"},
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertTrue(any(hdrs.get("authorization") == "token tok_secret_123" for _, hdrs in forge_srv.requests))
            self.assertGreater(len(cdn_srv.requests), 0)
            for path, hdrs in cdn_srv.requests:
                self.assertNotIn("authorization", hdrs, msg=f"token leaked across redirect to CDN on {path}")

            # Negative control: GITHUB_TOKEN for https://github.com is NOT sent to a different forge host.
            forge_srv.requests.clear()
            out_dir2 = self.tmp_path / "no-leak"
            res2 = run_fetch(
                ["--out", str(out_dir2), "--server-url", forge_srv.base_url, "--allow-insecure-local"],
                env_overrides={
                    "GITHUB_TOKEN": "ghs_super_secret_token",
                    "GITHUB_SERVER_URL": "https://github.com",
                },
            )
            self.assertEqual(res2.returncode, 0, msg=res2.stderr)
            for path, hdrs in forge_srv.requests:
                self.assertNotIn("authorization", hdrs, msg=f"GITHUB_TOKEN leaked to non-matching host on {path}")

    def test_rejects_tag_path_traversal_and_preserves_existing_out(self):
        existing = self.tmp_path / "existing-sapphire"
        existing.mkdir()
        sentinel = existing / "keep.txt"
        sentinel.write_text("intact", encoding="utf-8")

        with MockForgeServer({}) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": "../../../../tmp/evil",
                    "assets": [
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)
            res = run_fetch(
                ["--out", str(existing), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("invalid release tag_name", res.stderr.lower())
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "intact")

    def test_rejects_non_https_redirect_target(self):
        with MockForgeServer({}) as srv:
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (
                302,
                "http://evil.example.com/release.json",
                b"",
            )
            out_dir = self.tmp_path / "bad-redir"
            res = run_fetch(
                ["--out", str(out_dir), "--server-url", srv.base_url, "--allow-insecure-local"]
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("non-https", res.stderr.lower())

    def test_rejects_newline_in_out_when_writing_github_env(self):
        tag = "v0.29.0"
        top_dir = f"sapphire-{tag}-linux-{self.arch}"
        tar_bytes = build_tarball(top_dir)
        routes, tar_name = self._make_release_routes(api_prefix="/api/v1", tag=tag, tarball_bytes=tar_bytes)

        with MockForgeServer(routes) as srv:
            rel_json = json.dumps(
                {
                    "tag_name": tag,
                    "assets": [
                        {"name": tar_name, "browser_download_url": f"{srv.base_url}/dl/{tar_name}"},
                        {"name": "SHA256SUMS", "browser_download_url": f"{srv.base_url}/dl/SHA256SUMS"},
                    ],
                }
            ).encode("utf-8")
            srv.routes["/api/v1/repos/sharkkhq/sapphire/releases/latest"] = (200, "application/json", rel_json)
            gh_env = self.tmp_path / "github_env"
            gh_env.write_text("", encoding="utf-8")
            bad_out = self.tmp_path / "bad\nINJECTED=1"
            res = run_fetch(
                ["--out", str(bad_out), "--server-url", srv.base_url, "--allow-insecure-local", "--github-env"],
                env_overrides={"GITHUB_ENV": str(gh_env)},
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("newline", res.stderr.lower())
            self.assertEqual(gh_env.read_text(encoding="utf-8"), "")


if __name__ == "__main__":
    unittest.main()
