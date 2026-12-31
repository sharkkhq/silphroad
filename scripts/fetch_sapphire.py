#!/usr/bin/env python3
"""Fetch and verify the Sapphire + Hydro toolchain for Silph Road."""

import argparse
import base64
import hashlib
import json
import os
import platform
import re
import secrets
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path, PurePosixPath

REQUIRED_STDLIB = (
    ("std/crypto/noise_ikpsk2.hydro", "std/crypto/noise_ikpsk2.asm"),
    ("std/net/stun.hydro", "std/net/stun.asm"),
    ("std/os/tun.asm", "std/os/tun.hydro"),
    ("std/net/udp.hydro", "std/net/udp.asm"),
)

GITHUB_HOSTS = frozenset({"github.com", "api.github.com"})
LOCALHOST_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
TAG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")
MAX_JSON_BYTES = 16 * 1024 * 1024
MAX_DOWNLOAD_BYTES = 512 * 1024 * 1024
MAX_TAR_MEMBERS = 10000
MAX_EXTRACTED_BYTES = 1024 * 1024 * 1024
SCRUBBED_ENV_KEYS = ("PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "TERM", "USER")


class FetchError(Exception):
    """Raised when fetching, verifying, or validating Sapphire fails."""


def log(msg: str) -> None:
    print(f"fetch_sapphire: {msg}", file=sys.stderr)


def detect_arch() -> str:
    system = platform.system()
    if system != "Linux":
        raise FetchError(f"unsupported host OS (Linux required): {system}")
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        return "x86_64"
    if machine in ("aarch64", "arm64"):
        return "aarch64"
    raise FetchError(f"unsupported host architecture: {machine}")


def normalize_origin(url: str) -> tuple[str, str]:
    parsed = urllib.parse.urlparse(url)
    scheme = (parsed.scheme or "").lower()
    host = (parsed.hostname or "").lower()
    if not scheme or not host:
        return "", ""
    port = parsed.port
    default_port = 443 if scheme == "https" else 80 if scheme == "http" else None
    netloc = f"{host}:{port}" if (port is not None and port != default_port) else host
    return scheme, netloc


def normalize_host(url: str) -> str:
    return normalize_origin(url)[1]


def validate_repo(repo: str) -> str:
    if not REPO_RE.match(repo):
        raise FetchError(f"invalid repository specifier: {repo}")
    owner, name = repo.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise FetchError(f"invalid repository specifier: {repo}")
    return repo


def validate_tag(tag: str, context: str = "release tag") -> str:
    if not isinstance(tag, str) or not TAG_RE.match(tag) or tag in (".", "..") or ".." in tag:
        raise FetchError(f"invalid {context}: {tag!r}")
    return tag


def validate_url(url: str, *, allow_insecure_local: bool = False) -> str:
    parsed = urllib.parse.urlparse(url)
    if not parsed.scheme or not parsed.netloc:
        raise FetchError(f"invalid URL: {url}")
    scheme = parsed.scheme.lower()
    if scheme == "https":
        return url
    if scheme == "http" and allow_insecure_local and (parsed.hostname or "").lower() in LOCALHOST_HOSTS:
        return url
    raise FetchError(f"refusing non-HTTPS URL: {url}")


def resolve_token(cli_token: str | None, server_url: str) -> str | None:
    if cli_token:
        return cli_token
    sapphire_token = os.environ.get("SAPPHIRE_TOKEN")
    if sapphire_token:
        return sapphire_token
    github_token = os.environ.get("GITHUB_TOKEN")
    if not github_token:
        return None
    gh_server = os.environ.get("GITHUB_SERVER_URL") or "https://github.com"
    if normalize_origin(server_url) == normalize_origin(gh_server):
        return github_token
    return None


def resolve_api_config(server_url: str, *, allow_insecure_local: bool) -> tuple[str, str]:
    """Return (api_style, api_base_url) where api_style is 'github' or 'gitea'."""
    server_url = server_url.rstrip("/")
    validate_url(server_url, allow_insecure_local=allow_insecure_local)
    parsed = urllib.parse.urlparse(server_url)
    hostname = (parsed.hostname or "").lower()
    gh_api = (os.environ.get("GITHUB_API_URL") or "").rstrip("/")

    if hostname in GITHUB_HOSTS:
        if gh_api:
            validate_url(gh_api, allow_insecure_local=allow_insecure_local)
            api_hostname = (urllib.parse.urlparse(gh_api).hostname or "").lower()
            if api_hostname not in GITHUB_HOSTS:
                raise FetchError(
                    f"refusing GITHUB_API_URL {gh_api!r} with non-GitHub host for {server_url!r}"
                )
            return "github", gh_api
        return "github", "https://api.github.com"

    # For local test servers only, allow GITHUB_API_URL on the exact same origin to test GitHub API mode.
    if allow_insecure_local and hostname in LOCALHOST_HOSTS and gh_api:
        if normalize_origin(gh_api) == normalize_origin(server_url):
            validate_url(gh_api, allow_insecure_local=allow_insecure_local)
            return "github", gh_api

    api_base = f"{server_url}/api/v1"
    validate_url(api_base, allow_insecure_local=allow_insecure_local)
    return "gitea", api_base


class SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Redirect handler that enforces HTTPS and prevents leaking Authorization across origins."""

    def __init__(self, *, allow_insecure_local: bool) -> None:
        super().__init__()
        self.allow_insecure_local = allow_insecure_local

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        resolved = urllib.parse.urljoin(req.full_url, newurl)
        validate_url(resolved, allow_insecure_local=self.allow_insecure_local)
        new_req = super().redirect_request(req, fp, code, msg, headers, resolved)
        if new_req is not None:
            if normalize_origin(resolved) != normalize_origin(req.full_url):
                new_req.remove_header("Authorization")
                new_req.unredirected_hdrs.pop("Authorization", None)
        return new_req


def build_opener(*, allow_insecure_local: bool) -> urllib.request.OpenerDirector:
    return urllib.request.build_opener(SafeRedirectHandler(allow_insecure_local=allow_insecure_local))


def make_request(
    url: str,
    *,
    token: str | None,
    api_style: str,
    accept: str | None,
    allow_insecure_local: bool,
) -> urllib.request.Request:
    validate_url(url, allow_insecure_local=allow_insecure_local)
    headers = {"User-Agent": "silphroad-fetch-sapphire/1.0"}
    if accept:
        headers["Accept"] = accept
    if token:
        scheme = "Bearer" if api_style == "github" else "token"
        headers["Authorization"] = f"{scheme} {token}"
    return urllib.request.Request(url, headers=headers)


def fetch_json(
    url: str,
    *,
    opener: urllib.request.OpenerDirector,
    token: str | None,
    api_style: str,
    allow_insecure_local: bool,
) -> dict:
    accept = "application/vnd.github+json" if api_style == "github" else "application/json"
    req = make_request(
        url,
        token=token,
        api_style=api_style,
        accept=accept,
        allow_insecure_local=allow_insecure_local,
    )
    try:
        with opener.open(req, timeout=60) as resp:
            validate_url(resp.geturl(), allow_insecure_local=allow_insecure_local)
            data = resp.read(MAX_JSON_BYTES + 1)
            if len(data) > MAX_JSON_BYTES:
                raise FetchError(f"JSON response from {url} exceeds {MAX_JSON_BYTES} bytes")
    except urllib.error.HTTPError as exc:
        raise FetchError(f"HTTP {exc.code} fetching {url}: {exc.reason}") from exc
    except urllib.error.URLError as exc:
        raise FetchError(f"network error fetching {url}: {exc.reason}") from exc
    try:
        parsed = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise FetchError(f"invalid JSON from {url}: {exc}") from exc
    if not isinstance(parsed, dict):
        raise FetchError(f"unexpected JSON payload from {url}")
    return parsed


def download_file(
    url: str,
    dest: Path,
    *,
    opener: urllib.request.OpenerDirector,
    token: str | None,
    api_style: str,
    server_origin: tuple[str, str],
    allow_insecure_local: bool,
) -> None:
    validate_url(url, allow_insecure_local=allow_insecure_local)
    # Only send token when downloading from the exact same origin as server_url.
    send_token = token if normalize_origin(url) == server_origin else None
    req = make_request(
        url,
        token=send_token,
        api_style=api_style,
        accept="application/octet-stream",
        allow_insecure_local=allow_insecure_local,
    )
    try:
        with opener.open(req, timeout=300) as resp:
            validate_url(resp.geturl(), allow_insecure_local=allow_insecure_local)
            total = 0
            with open(dest, "wb") as out_f:
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > MAX_DOWNLOAD_BYTES:
                        raise FetchError(f"download from {url} exceeds {MAX_DOWNLOAD_BYTES} bytes")
                    out_f.write(chunk)
    except urllib.error.HTTPError as exc:
        raise FetchError(f"HTTP {exc.code} downloading {url}: {exc.reason}") from exc
    except urllib.error.URLError as exc:
        raise FetchError(f"network error downloading {url}: {exc.reason}") from exc


def parse_sha256sums(text: str, target_filename: str) -> str:
    matched: str | None = None
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        digest, fname = parts[0], parts[1].strip()
        if fname.startswith("*"):
            fname = fname[1:]
        if fname.startswith("./"):
            fname = fname[2:]
        if fname == target_filename:
            if not HEX64_RE.match(digest):
                raise FetchError(f"invalid SHA-256 digest in SHA256SUMS for {target_filename}")
            low = digest.lower()
            if matched is not None and matched != low:
                raise FetchError(f"conflicting SHA256SUMS entries for {target_filename}")
            matched = low
    if matched is None:
        raise FetchError(f"SHA256SUMS does not contain an entry for {target_filename}")
    return matched


def compute_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest().lower()


def safe_extract_tarball(tarball_path: Path, extract_dir: Path) -> Path:
    extract_root = os.path.realpath(str(extract_dir))
    os.makedirs(extract_root, exist_ok=True)
    try:
        tf = tarfile.open(tarball_path, mode="r:gz")
    except (tarfile.TarError, OSError) as exc:
        raise FetchError(f"failed to open tarball {tarball_path}: {exc}") from exc

    with tf:
        members = tf.getmembers()
        if not members:
            raise FetchError("tarball is empty")
        if len(members) > MAX_TAR_MEMBERS:
            raise FetchError(f"tarball exceeds {MAX_TAR_MEMBERS} members")

        validated: list[tuple[tarfile.TarInfo, str]] = []
        symlinks: list[tuple[tarfile.TarInfo, str, str]] = []
        total_bytes = 0
        for m in members:
            if not (m.isfile() or m.isdir() or m.issym()):
                raise FetchError(f"refusing unsupported tar member type (non-file/non-dir/non-symlink): {m.name}")
            name = m.name
            if not name or name.startswith("/") or name.startswith("\\") or os.path.isabs(name):
                raise FetchError(f"refusing absolute tar member path: {name}")
            if "\\" in name:
                raise FetchError(f"refusing backslash in tar member path: {name}")
            parts = PurePosixPath(name).parts
            if any(part == ".." for part in parts):
                raise FetchError(f"refusing path traversal in tar member: {name}")
            target = os.path.normpath(os.path.join(extract_root, *parts))
            if target != extract_root and not target.startswith(extract_root + os.sep):
                raise FetchError(f"refusing tar member escaping staging root: {name}")
            if (m.isfile() or m.issym()) and target == extract_root:
                raise FetchError(f"refusing tar member targeting extraction root: {name}")
            if m.issym():
                linkname = m.linkname
                if not linkname or linkname.startswith("/") or linkname.startswith("\\") or os.path.isabs(linkname) or "\\" in linkname:
                    raise FetchError(f"refusing unsafe symlink target in tar member {name}: {linkname}")
                resolved_link = os.path.normpath(os.path.join(os.path.dirname(target), linkname))
                if not resolved_link.startswith(extract_root + os.sep):
                    raise FetchError(f"refusing symlink escaping staging root: {name} -> {linkname}")
                symlinks.append((m, target, linkname))
                continue
            if m.isfile():
                total_bytes += max(m.size, 0)
                if total_bytes > MAX_EXTRACTED_BYTES:
                    raise FetchError(f"tarball extracted size exceeds {MAX_EXTRACTED_BYTES} bytes")
            validated.append((m, target))

        extracted_total = 0
        for m, target in validated:
            if m.isdir():
                os.makedirs(target, exist_ok=True)
            else:
                os.makedirs(os.path.dirname(target), exist_ok=True)
                src = tf.extractfile(m)
                if src is None:
                    raise FetchError(f"unable to extract regular file: {m.name}")
                with src, open(target, "wb") as dst:
                    while True:
                        chunk = src.read(65536)
                        if not chunk:
                            break
                        extracted_total += len(chunk)
                        if extracted_total > MAX_EXTRACTED_BYTES:
                            raise FetchError(f"tarball extracted size exceeds {MAX_EXTRACTED_BYTES} bytes")
                        dst.write(chunk)
                mode = 0o755 if (m.mode & 0o111) else 0o644
                os.chmod(target, mode)

        for m, target, linkname in symlinks:
            parent = os.path.dirname(target)
            os.makedirs(parent, exist_ok=True)
            real_parent = os.path.realpath(parent)
            if real_parent != extract_root and not real_parent.startswith(extract_root + os.sep):
                raise FetchError(f"refusing symlink parent escaping staging root: {m.name}")
            if os.path.lexists(target):
                raise FetchError(f"refusing duplicate tar member for symlink: {m.name}")
            os.symlink(linkname, target)

        for m, target, linkname in symlinks:
            real_target = os.path.realpath(target)
            if not real_target.startswith(extract_root + os.sep):
                raise FetchError(f"refusing symlink escaping staging root: {m.name} -> {linkname}")

    entries = list(Path(extract_root).iterdir())
    if len(entries) == 1 and entries[0].is_dir():
        return entries[0]
    return Path(extract_root)


def validate_toolchain(root: Path) -> tuple[list[str], list[str]]:
    """Return (missing_binaries, missing_stdlib) for a Sapphire root directory."""
    bin_layout = (root / "bin" / "sapphire", root / "bin" / "hydro")
    git_layout = (root / "sapphire", root / "hydro")

    def is_exec(p: Path) -> bool:
        return p.is_file() and os.access(p, os.X_OK)

    missing_bins: list[str] = []
    if all(is_exec(p) for p in bin_layout) or all(is_exec(p) for p in git_layout):
        pass
    else:
        missing_bins.append("bin/sapphire + bin/hydro (or sapphire + hydro)")

    missing_stdlib = [
        " or ".join(alts)
        for alts in REQUIRED_STDLIB
        if not any((root / rel).is_file() for rel in alts)
    ]
    return missing_bins, missing_stdlib


def fetch_from_release(
    *,
    stage_parent: Path,
    version: str,
    repo: str,
    server_url: str,
    token: str | None,
    arch: str,
    allow_insecure_local: bool,
) -> tuple[str, Path, list[str], list[str]]:
    api_style, api_base = resolve_api_config(server_url, allow_insecure_local=allow_insecure_local)
    opener = build_opener(allow_insecure_local=allow_insecure_local)
    server_origin = normalize_origin(server_url)
    api_origin = normalize_origin(api_base)

    if version == "latest":
        rel_url = f"{api_base}/repos/{repo}/releases/latest"
    else:
        validate_tag(version, "requested version")
        encoded_tag = urllib.parse.quote(version, safe="")
        rel_url = f"{api_base}/repos/{repo}/releases/tags/{encoded_tag}"

    api_host = (urllib.parse.urlparse(api_base).hostname or "").lower()
    api_token = token if (api_origin == server_origin or (api_style == "github" and api_host in GITHUB_HOSTS)) else None

    log(f"querying release metadata from {rel_url}")
    release = fetch_json(
        rel_url,
        opener=opener,
        token=api_token,
        api_style=api_style,
        allow_insecure_local=allow_insecure_local,
    )

    tag = validate_tag(release.get("tag_name", ""), "release tag_name")
    if version != "latest" and tag != version:
        raise FetchError(f"release tag_name {tag!r} does not match requested version {version!r}")

    assets = release.get("assets")
    if not isinstance(assets, list):
        raise FetchError(f"release {tag} has no assets list")

    tarball_name = f"sapphire-{tag}-linux-{arch}.tar.gz"
    asset_urls: dict[str, str] = {}
    for asset in assets:
        if not isinstance(asset, dict):
            continue
        name = asset.get("name")
        dl_url = asset.get("browser_download_url")
        if isinstance(name, str) and isinstance(dl_url, str):
            asset_urls[name] = dl_url

    if tarball_name not in asset_urls:
        raise FetchError(f"release {tag} is missing asset {tarball_name}")
    if "SHA256SUMS" not in asset_urls:
        raise FetchError(f"release {tag} is missing asset SHA256SUMS")

    dl_dir = stage_parent / "downloads"
    dl_dir.mkdir(parents=True, exist_ok=True)
    sums_path = dl_dir / "SHA256SUMS"
    tarball_path = dl_dir / tarball_name

    log(f"downloading SHA256SUMS and {tarball_name} for {tag}")
    download_file(
        asset_urls["SHA256SUMS"],
        sums_path,
        opener=opener,
        token=token,
        api_style=api_style,
        server_origin=server_origin,
        allow_insecure_local=allow_insecure_local,
    )
    download_file(
        asset_urls[tarball_name],
        tarball_path,
        opener=opener,
        token=token,
        api_style=api_style,
        server_origin=server_origin,
        allow_insecure_local=allow_insecure_local,
    )

    expected_sha = parse_sha256sums(sums_path.read_text(encoding="utf-8", errors="replace"), tarball_name)
    actual_sha = compute_sha256(tarball_path)
    if actual_sha != expected_sha:
        raise FetchError(
            f"SHA-256 checksum mismatch for {tarball_name}: expected {expected_sha}, got {actual_sha}"
        )
    log(f"verified SHA-256 for {tarball_name}: {actual_sha}")

    extract_dir = stage_parent / "extract"
    staged_root = safe_extract_tarball(tarball_path, extract_dir)
    missing_bins, missing_stdlib = validate_toolchain(staged_root)
    return tag, staged_root, missing_bins, missing_stdlib


def _scrubbed_env() -> dict[str, str]:
    env = {k: os.environ[k] for k in SCRUBBED_ENV_KEYS if k in os.environ}
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def fetch_from_main(
    *,
    stage_parent: Path,
    repo: str,
    server_url: str,
    token: str | None,
    allow_insecure_local: bool,
) -> Path:
    git_url = f"{server_url.rstrip('/')}/{repo}.git"
    validate_url(git_url, allow_insecure_local=allow_insecure_local)
    clone_dir = stage_parent / "sapphire-main"

    clone_env = _scrubbed_env()
    if token:
        basic = base64.b64encode(f"x-access-token:{token}".encode("utf-8")).decode("ascii")
        clone_env["GIT_CONFIG_COUNT"] = "1"
        clone_env["GIT_CONFIG_KEY_0"] = f"http.{server_url.rstrip('/')}/.extraHeader"
        clone_env["GIT_CONFIG_VALUE_0"] = f"Authorization: Basic {basic}"

    log(f"shallow-cloning {git_url} (branch main)")
    try:
        res = subprocess.run(
            ["git", "clone", "--depth=1", "--branch", "main", "--single-branch", git_url, str(clone_dir)],
            env=clone_env,
            stdout=sys.stderr,
            stderr=sys.stderr,
            check=False,
        )
    except OSError as exc:
        raise FetchError(f"failed to execute git: {exc}") from exc
    if res.returncode != 0:
        raise FetchError(f"git clone failed for {git_url} (exit {res.returncode})")

    log("bootstrapping sapphire and hydro from source (make -j2 hydro)")
    build_env = _scrubbed_env()
    try:
        res = subprocess.run(
            ["make", "-C", str(clone_dir), "-j2", "hydro"],
            env=build_env,
            stdout=sys.stderr,
            stderr=sys.stderr,
            check=False,
        )
    except OSError as exc:
        raise FetchError(f"failed to execute make: {exc}") from exc
    if res.returncode != 0:
        raise FetchError(f"make -j2 hydro failed in {clone_dir} (exit {res.returncode})")

    missing_bins, missing_stdlib = validate_toolchain(clone_dir)
    if missing_bins or missing_stdlib:
        details = ", ".join(missing_bins + missing_stdlib)
        raise FetchError(f"bootstrapped Sapphire main is incomplete; missing: {details}")
    return clone_dir


def atomic_replace_dir(staged_root: Path, dest: Path) -> None:
    backup = dest.parent / f".{dest.name}.backup.{os.getpid()}.{secrets.token_hex(6)}"
    had_existing = dest.exists() or dest.is_symlink()
    if had_existing:
        os.rename(dest, backup)
    try:
        os.rename(staged_root, dest)
    except Exception:
        if had_existing and (backup.exists() or backup.is_symlink()) and not dest.exists():
            try:
                os.rename(backup, dest)
            except OSError as restore_exc:
                log(f"warning: failed to restore backup {backup} to {dest}: {restore_exc}")
        raise
    if had_existing and (backup.exists() or backup.is_symlink()):
        if backup.is_symlink() or backup.is_file():
            backup.unlink(missing_ok=True)
        else:
            shutil.rmtree(backup, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fetch and verify Sapphire + Hydro toolchain.")
    parser.add_argument("--out", required=True, help="Destination directory for Sapphire toolchain root")
    parser.add_argument(
        "--version",
        default=os.environ.get("SAPPHIRE_VERSION") or "latest",
        help="Release tag, 'latest', or 'main' (default: SAPPHIRE_VERSION or 'latest')",
    )
    parser.add_argument(
        "--repo",
        default=os.environ.get("SAPPHIRE_REPO") or "sharkkhq/sapphire",
        help="Repository OWNER/REPO (default: SAPPHIRE_REPO or sharkkhq/sapphire)",
    )
    parser.add_argument(
        "--server-url",
        default=os.environ.get("SAPPHIRE_SERVER_URL") or "https://github.com",
        help="Forge server URL (default: SAPPHIRE_SERVER_URL or https://github.com)",
    )
    parser.add_argument(
        "--token",
        default=None,
        help="Auth token (default: SAPPHIRE_TOKEN, or GITHUB_TOKEN when server origin matches)",
    )
    parser.add_argument(
        "--allow-main-fallback",
        action="store_true",
        default=os.environ.get("SAPPHIRE_ALLOW_MAIN_FALLBACK") == "1",
        help="Allow falling back to bootstrapping main when --version latest lacks required stdlib modules",
    )
    parser.add_argument(
        "--strict-release",
        action="store_true",
        help="Fail instead of falling back to main (overrides --allow-main-fallback)",
    )
    parser.add_argument(
        "--allow-insecure-local",
        action="store_true",
        help="Allow http://localhost or http://127.0.0.1 for local testing only",
    )
    parser.add_argument(
        "--github-env",
        action="store_true",
        help="If GITHUB_ENV is set, append SAPPHIRE_ROOT=<abs_out>",
    )
    args = parser.parse_args(argv)

    try:
        validate_repo(args.repo)
        validate_url(args.server_url, allow_insecure_local=args.allow_insecure_local)
        arch = detect_arch()
        token = resolve_token(args.token, args.server_url)
        allow_fallback = bool(args.allow_main_fallback) and not bool(args.strict_release)

        abs_out = Path(os.path.abspath(args.out))
        abs_out.parent.mkdir(parents=True, exist_ok=True)
        tmp_dir = Path(tempfile.mkdtemp(prefix=".fetch_sapphire.", dir=str(abs_out.parent)))

        try:
            if args.version == "main":
                staged_root = fetch_from_main(
                    stage_parent=tmp_dir,
                    repo=args.repo,
                    server_url=args.server_url,
                    token=token,
                    allow_insecure_local=args.allow_insecure_local,
                )
            else:
                tag, staged_root, missing_bins, missing_stdlib = fetch_from_release(
                    stage_parent=tmp_dir,
                    version=args.version,
                    repo=args.repo,
                    server_url=args.server_url,
                    token=token,
                    arch=arch,
                    allow_insecure_local=args.allow_insecure_local,
                )
                if missing_bins:
                    raise FetchError(f"release {tag} is missing required executables: {', '.join(missing_bins)}")
                if missing_stdlib:
                    missing_str = ", ".join(missing_stdlib)
                    if args.version == "latest" and allow_fallback:
                        warn_msg = (
                            f"Sapphire release {tag} lacks required SilphRoad stdlib modules "
                            f"({missing_str}); falling back to {args.repo} main"
                        )
                        if os.environ.get("GITHUB_ACTIONS") == "true":
                            print(f"::warning::{warn_msg}", file=sys.stderr)
                        log(f"warning: {warn_msg}")
                        staged_root = fetch_from_main(
                            stage_parent=tmp_dir,
                            repo=args.repo,
                            server_url=args.server_url,
                            token=token,
                            allow_insecure_local=args.allow_insecure_local,
                        )
                    else:
                        raise FetchError(
                            f"release {tag} lacks required SilphRoad stdlib modules: {missing_str}"
                        )

            atomic_replace_dir(staged_root, abs_out)
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

        if args.github_env:
            if "\n" in str(abs_out) or "\r" in str(abs_out):
                raise FetchError("refusing to write --out path containing newline to GITHUB_ENV")
            gh_env = os.environ.get("GITHUB_ENV")
            if gh_env:
                with open(gh_env, "a", encoding="utf-8") as env_f:
                    env_f.write(f"SAPPHIRE_ROOT={abs_out}\n")

        print(str(abs_out))
        return 0
    except (FetchError, OSError) as exc:
        log(f"error: {exc}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
