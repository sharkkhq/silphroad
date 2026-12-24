#!/usr/bin/env python3
"""Dual-forge release publisher for Silph Road (GitHub Actions / Gitea Actions).

Python 3 standard library only. Detects whether the forge is GitHub
(`github.com` / `api.github.com`) or a Gitea/Forgejo instance (any other host),
then idempotently creates or updates the release for `--tag` and uploads all
release assets. Re-running replaces stale assets of the same name and updates
the release metadata in place.

Security notes:
  * All network URLs must be HTTPS. Plain HTTP is only accepted for loopback
    test servers explicitly enabled with `--allow-insecure-local`.
  * Asset filenames are rejected if they contain characters that could break
    multipart headers or paths (`"`, CR, LF, NUL).
  * Gitea uploads use a cryptographically random multipart boundary so binary
    payloads can never collide with the boundary delimiter.
"""

from __future__ import annotations

import argparse
import json
import mimetypes
import os
import re
import secrets
import stat
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

USER_AGENT = "silphroad-release-publisher/1.0"
GITHUB_HOSTS = ("github.com", "api.github.com")
LOCAL_HOSTS = ("127.0.0.1", "localhost")
BAD_FILENAME_CHARS = ('"', "\\", "\r", "\n", "\0")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")


class PublishError(Exception):
    """User-facing validation or API error."""


def validate_url(url: str, allow_insecure_local: bool, what: str) -> urllib.parse.SplitResult:
    """Require HTTPS, optionally allowing http:// on loopback for tests."""
    parts = urllib.parse.urlsplit(url)
    if not parts.hostname:
        raise PublishError(f"{what}: URL has no host: {url!r}")
    if parts.scheme == "https":
        return parts
    if parts.scheme == "http" and allow_insecure_local and parts.hostname in LOCAL_HOSTS:
        return parts
    raise PublishError(
        f"{what}: refusing URL {url!r}; https:// is required "
        "(plain http is only allowed for local test servers with --allow-insecure-local)"
    )


def is_github_server(server_url: str) -> bool:
    return urllib.parse.urlsplit(server_url).hostname in GITHUB_HOSTS


def resolve_api_base(server_url: str, is_github: bool, allow_insecure_local: bool = False) -> str:
    if is_github:
        host = urllib.parse.urlsplit(server_url).hostname
        if host in GITHUB_HOSTS:
            env_api = (os.environ.get("GITHUB_API_URL") or "").rstrip("/")
            if env_api:
                parts = validate_url(env_api, allow_insecure_local, "API base URL")
                allowed = set(GITHUB_HOSTS)
                if allow_insecure_local:
                    allowed.update(LOCAL_HOSTS)
                if parts.hostname not in allowed:
                    raise PublishError(
                        f"API base URL: refusing non-GitHub GITHUB_API_URL host {parts.hostname!r}"
                    )
                return env_api
            return "https://api.github.com"
        return "https://api.github.com"
    return f"{server_url.rstrip('/')}/api/v1"


def validate_asset(path: Path) -> None:
    name = path.name
    if not name or name in (".", ".."):
        raise PublishError(f"invalid asset filename: {path}")
    for bad in BAD_FILENAME_CHARS:
        if bad in name:
            raise PublishError(f"invalid character {bad!r} in asset filename: {name!r}")
    try:
        st = path.stat()
    except FileNotFoundError as exc:
        raise PublishError(f"asset not found: {path}") from exc
    except OSError as exc:
        raise PublishError(f"cannot stat asset {path}: {exc}") from exc
    if not stat.S_ISREG(st.st_mode):
        raise PublishError(f"asset is not a regular file: {path}")


def validate_tag(tag: str) -> None:
    if not tag:
        raise PublishError("--tag must not be empty")
    if tag.startswith("-"):
        raise PublishError(f"tag must not start with '-': {tag!r}")
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in tag):
        raise PublishError(f"invalid characters in tag: {tag!r}")


def validate_repo(repo: str) -> None:
    if not REPO_RE.match(repo):
        raise PublishError("--repo must be OWNER/REPO")
    owner, name = repo.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise PublishError("--repo must be OWNER/REPO")


def _trim_blank_lines(body: str) -> str:
    lines = body.splitlines()
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    return "\n".join(lines)


def extract_changelog_section(text: str, semver: str) -> str | None:
    """Extract the body of `## [<semver>]` from CHANGELOG markdown.

    Matches the heading only at the start of a line and only when the bracket
    closes immediately after `semver` (so `0.1.0` never matches `0.1.0-rc.1`).
    The section ends at the next `## [` heading.
    """
    pattern = re.compile(r"^## \[" + re.escape(semver) + r"\](?:$|[ \t-])")
    lines = text.splitlines()
    start = None
    for i, line in enumerate(lines):
        if pattern.match(line):
            start = i + 1
            break
    if start is None:
        return None
    end = len(lines)
    for j in range(start, len(lines)):
        if lines[j].startswith("## ["):
            end = j
            break
    return _trim_blank_lines("\n".join(lines[start:end]))


def git_release_notes(tag: str) -> str:
    try:
        prev = subprocess.check_output(
            ["git", "describe", "--tags", "--abbrev=0", f"{tag}^"],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
    except Exception:
        prev = ""
    if prev:
        cmd = ["git", "log", "--no-merges", "--pretty=format:- %s (%h)", f"{prev}..{tag}", "--"]
    else:
        cmd = ["git", "log", "--no-merges", "--pretty=format:- %s (%h)", "-n", "30", "HEAD", "--"]
    try:
        changes = subprocess.check_output(cmd, stderr=subprocess.DEVNULL, text=True).strip()
    except Exception:
        changes = ""
    if not changes:
        return "See CHANGELOG.md for details."
    return f"### Changes\n{changes}"


def build_release_notes(
    tag: str,
    assets: list[Path],
    changelog: str | None,
    notes_file: str | None,
) -> tuple[str, str]:
    """Return (markdown_body, notes_source)."""
    if notes_file:
        node = Path(notes_file)
        if not node.is_file():
            raise PublishError(f"notes file not found: {node}")
        section = node.read_text(encoding="utf-8")
        source = "notes-file"
    else:
        semver = tag[1:] if tag[:1] in ("v", "V") else tag
        section: str | None = None
        source = "git-log"
        if changelog:
            cpath = Path(changelog)
            if cpath.is_file():
                section = extract_changelog_section(cpath.read_text(encoding="utf-8"), semver)
                if section is not None:
                    source = "changelog"
        if section is None:
            section = git_release_notes(tag)
            source = "git-log"

    summary = "Release artifacts: " + ", ".join(f"`{a.name}`" for a in assets) + "."
    header = f"## Silph Road {tag}\n\n{summary}\n"
    section = section.strip()
    if section:
        return f"{header}\n{section}\n", source
    return header, source


def _normalize_origin(url: str) -> tuple[str, str]:
    parts = urllib.parse.urlsplit(url)
    scheme = (parts.scheme or "").lower()
    host = (parts.hostname or "").lower()
    port = parts.port
    default_port = 443 if scheme == "https" else 80 if scheme == "http" else None
    netloc = f"{host}:{port}" if (port is not None and port != default_port) else host
    return scheme, netloc


class SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Enforce HTTPS on redirects, block mutating redirects, and strip auth cross-origin."""

    def __init__(self, *, allow_insecure_local: bool) -> None:
        super().__init__()
        self.allow_insecure_local = allow_insecure_local

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        resolved = urllib.parse.urljoin(req.full_url, newurl)
        validate_url(resolved, self.allow_insecure_local, "redirect URL")
        method = req.get_method().upper()
        if method not in ("GET", "HEAD"):
            raise PublishError(f"refusing {code} redirect on {method} request to {resolved!r}")
        new_req = super().redirect_request(req, fp, code, msg, headers, resolved)
        if new_req is not None and _normalize_origin(resolved) != _normalize_origin(req.full_url):
            new_req.remove_header("Authorization")
            new_req.unredirected_hdrs.pop("Authorization", None)
        return new_req


class ForgeClient:
    def __init__(
        self,
        server_url: str,
        repo: str,
        token: str,
        is_github: bool,
        allow_insecure_local: bool = False,
    ) -> None:
        validate_repo(repo)
        self.server_url = server_url.rstrip("/")
        self.repo = repo
        self.token = token
        self.is_github = is_github
        self.allow_insecure_local = allow_insecure_local
        self.api_base = resolve_api_base(server_url, is_github, allow_insecure_local=allow_insecure_local)
        validate_url(self.api_base, allow_insecure_local, "API base URL")
        self.auth_header = f"Bearer {token}" if is_github else f"token {token}"
        self.opener = urllib.request.build_opener(
            SafeRedirectHandler(allow_insecure_local=allow_insecure_local)
        )

    def _req(
        self,
        method: str,
        url: str,
        data: bytes | None = None,
        content_type: str = "application/json",
        allow_404: bool = False,
    ) -> tuple[int, dict | list | None]:
        validate_url(url, self.allow_insecure_local, f"{method} URL")
        headers = {
            "Authorization": self.auth_header,
            "Accept": "application/vnd.github+json" if self.is_github else "application/json",
            "User-Agent": USER_AGENT,
        }
        if data is not None:
            headers["Content-Type"] = content_type
        if self.is_github:
            headers["X-GitHub-Api-Version"] = "2022-11-28"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with self.opener.open(req, timeout=120) as resp:
                validate_url(resp.geturl(), self.allow_insecure_local, f"{method} response URL")
                raw = resp.read()
                if not raw:
                    return resp.status, None
                try:
                    return resp.status, json.loads(raw.decode("utf-8"))
                except ValueError:
                    return resp.status, None
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace")
            if allow_404 and exc.code == 404:
                return 404, None
            raise PublishError(f"{method} {url} failed ({exc.code}): {body}") from exc
        except urllib.error.URLError as exc:
            raise PublishError(f"{method} {url} failed: {exc.reason}") from exc
        except OSError as exc:
            raise PublishError(f"{method} {url} failed: {exc}") from exc

    def get_release_by_tag(self, tag: str) -> dict | None:
        qtag = urllib.parse.quote(tag, safe="")
        url = f"{self.api_base}/repos/{self.repo}/releases/tags/{qtag}"
        status, data = self._req("GET", url, allow_404=True)
        if status == 404 or not isinstance(data, dict):
            return None
        return data

    def ensure_release(self, tag: str, title: str, body: str, prerelease: bool) -> tuple[dict, bool]:
        """Return (release_dict, needs_publish).

        New releases are created as drafts so partial uploads are never publicly
        visible; callers must call `publish_release()` after all assets upload.
        """
        existing = self.get_release_by_tag(tag)
        if existing is not None:
            rel_id = existing["id"]
            keep_draft = bool(existing.get("draft", False))
            payload = {
                "tag_name": tag,
                "name": title,
                "body": body,
                "draft": keep_draft,
                "prerelease": prerelease,
            }
            encoded = json.dumps(payload).encode("utf-8")
            url = f"{self.api_base}/repos/{self.repo}/releases/{rel_id}"
            _, updated = self._req("PATCH", url, data=encoded)
            if not isinstance(updated, dict):
                updated = existing
            for key in ("id", "assets", "upload_url"):
                if not updated.get(key) and existing.get(key):
                    updated[key] = existing[key]
            print(f"Updated existing release id={updated.get('id', rel_id)} for tag {tag}")
            return updated, keep_draft

        payload = {
            "tag_name": tag,
            "name": title,
            "body": body,
            "draft": True,
            "prerelease": prerelease,
        }
        encoded = json.dumps(payload).encode("utf-8")
        url = f"{self.api_base}/repos/{self.repo}/releases"
        _, created = self._req("POST", url, data=encoded)
        if not isinstance(created, dict) or "id" not in created:
            raise PublishError("release creation response missing release id")
        print(f"Created draft release id={created['id']} for tag {tag}")
        return created, True

    def publish_release(self, release: dict, tag: str, title: str, body: str, prerelease: bool) -> dict:
        rel_id = release["id"]
        payload = {
            "tag_name": tag,
            "name": title,
            "body": body,
            "draft": False,
            "prerelease": prerelease,
        }
        encoded = json.dumps(payload).encode("utf-8")
        url = f"{self.api_base}/repos/{self.repo}/releases/{rel_id}"
        _, published = self._req("PATCH", url, data=encoded)
        print(f"Published release id={rel_id} for tag {tag}")
        return published if isinstance(published, dict) else release

    def delete_existing_asset(self, release: dict, asset_name: str) -> None:
        rel_id = release["id"]
        for asset in release.get("assets") or []:
            if asset.get("name") != asset_name:
                continue
            aid = asset["id"]
            if self.is_github:
                url = f"{self.api_base}/repos/{self.repo}/releases/assets/{aid}"
            else:
                url = f"{self.api_base}/repos/{self.repo}/releases/{rel_id}/assets/{aid}"
            self._req("DELETE", url)
            print(f"  Removed stale asset {asset_name} (id={aid})")

    def upload_asset(self, release: dict, path: Path) -> None:
        name = path.name
        try:
            raw = path.read_bytes()
        except OSError as exc:
            raise PublishError(f"cannot read asset {path}: {exc}") from exc
        self.delete_existing_asset(release, name)
        ctype = mimetypes.guess_type(name)[0] or "application/octet-stream"
        qname = urllib.parse.quote(name, safe="")
        if self.is_github:
            upload_url = release.get("upload_url")
            if not upload_url:
                raise PublishError("GitHub release response is missing upload_url")
            upload_base = str(upload_url).split("{", 1)[0]
            sep = "&" if "?" in upload_base else "?"
            url = f"{upload_base}{sep}name={qname}"
            self._req("POST", url, data=raw, content_type=ctype)
        else:
            rel_id = release["id"]
            url = f"{self.api_base}/repos/{self.repo}/releases/{rel_id}/assets?name={qname}"
            boundary = f"----SilphRoadReleaseBoundary{secrets.token_hex(16)}"
            head = (
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="attachment"; filename="{name}"\r\n'
                f"Content-Type: {ctype}\r\n\r\n"
            ).encode("utf-8")
            multipart = head + raw + f"\r\n--{boundary}--\r\n".encode("utf-8")
            self._req(
                "POST",
                url,
                data=multipart,
                content_type=f"multipart/form-data; boundary={boundary}",
            )
        print(f"  Uploaded {name} ({len(raw)} bytes)")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Publish Silph Road release assets to GitHub or Gitea")
    ap.add_argument("--tag", required=True, help="Release tag (e.g. v0.1.0)")
    ap.add_argument("--title", default="", help="Release title (default: Silph Road <tag>)")
    ap.add_argument("--changelog", default="", help="Path to CHANGELOG.md for release notes")
    ap.add_argument("--notes-file", default="", help="Explicit markdown file for release notes")
    ap.add_argument("--prerelease", action="store_true", help="Mark release as prerelease")
    ap.add_argument(
        "--server-url",
        default=os.environ.get("GITHUB_SERVER_URL") or "https://github.com",
        help="Forge server URL",
    )
    ap.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""), help="OWNER/REPO")
    ap.add_argument(
        "--token",
        default=os.environ.get("RELEASE_TOKEN") or os.environ.get("GITHUB_TOKEN", ""),
        help="API token (defaults to RELEASE_TOKEN or GITHUB_TOKEN)",
    )
    ap.add_argument(
        "--allow-insecure-local",
        action="store_true",
        help="Allow http://127.0.0.1 and http://localhost (unit tests only)",
    )
    ap.add_argument("--dry-run", action="store_true", help="Validate and print the plan without network calls")
    ap.add_argument("assets", nargs="+", help="Artifact files to upload")
    args = ap.parse_args(argv)

    try:
        validate_tag(args.tag)
        validate_url(args.server_url, args.allow_insecure_local, "server URL")
        is_github = is_github_server(args.server_url)
        api_base = resolve_api_base(
            args.server_url, is_github, allow_insecure_local=args.allow_insecure_local
        )
        validate_url(api_base, args.allow_insecure_local, "API base URL")

        asset_paths = [Path(a) for a in args.assets]
        for p in asset_paths:
            validate_asset(p)
        seen: set[str] = set()
        for p in asset_paths:
            if p.name in seen:
                raise PublishError(f"duplicate asset filename: {p.name}")
            seen.add(p.name)

        prerelease = bool(args.prerelease or ("-" in args.tag))
        title = args.title or f"Silph Road {args.tag}"
        body, notes_source = build_release_notes(
            args.tag,
            asset_paths,
            args.changelog or None,
            args.notes_file or None,
        )
        forge = "github" if is_github else "gitea"

        if args.dry_run:
            print(
                f"[dry-run] forge={forge} server={args.server_url} repo={args.repo} "
                f"tag={args.tag} title={title!r} prerelease={prerelease} "
                f"notes-source={notes_source}"
            )
            for p in asset_paths:
                print(f"  asset: {p} ({p.stat().st_size} bytes)")
            return 0

        if not args.repo:
            raise PublishError("--repo or GITHUB_REPOSITORY is required")
        if not args.token:
            raise PublishError("--token or GITHUB_TOKEN/RELEASE_TOKEN is required")

        client = ForgeClient(
            args.server_url,
            args.repo,
            args.token,
            is_github,
            allow_insecure_local=args.allow_insecure_local,
        )
        release, needs_publish = client.ensure_release(args.tag, title, body, prerelease)
        for p in asset_paths:
            client.upload_asset(release, p)
        if needs_publish:
            client.publish_release(release, args.tag, title, body, prerelease)
        print(
            f"Published {len(asset_paths)} asset(s) to {args.server_url}/{args.repo} "
            f"({args.tag}, forge={forge})"
        )
        return 0
    except PublishError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
