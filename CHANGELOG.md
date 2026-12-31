# Changelog

All notable changes to Silph Road will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.4] - 2026-12-31

### Fixed
- Migrate Silph Road stdlib imports to canonical Sapphire 2.0 `.hydro` paths so clean builds and CI/release pipelines succeed on Sapphire 2.0+.

## [0.3.3] - 2026-12-31

### Fixed
- Accept `.hydro` stdlib modules (`noise_ikpsk2.hydro`, `stun.hydro`, `udp.hydro`) alongside legacy `.asm` modules in `scripts/fetch_sapphire.py` for Sapphire 2.0+ toolchains.

## [0.3.2] - 2026-12-31

### Fixed
- Allow safe in-tree relative symlinks in `scripts/fetch_sapphire.py` so CI/release builds cleanly extract Sapphire 2.0+ toolchains while still rejecting absolute, escaping, or non-symlink special tar members.

## [0.3.1] - 2026-12-31

### Added
- Linux firewall auto-detection for `firewalld`, native `nftables`, `ufw`, and `iptables`/`ip6tables`, with an optional `backend` override.
- Real TLS 1.3 TCP relay transport (`--tcp-listen`, `--tcp-hub`, default port 443) with backward-compatible legacy hub framing detection, non-blocking `POLL_WRITE` backpressure, and reserved control-frame headroom.
- UDP-blocked enrollment and hub discovery: hubs advertise TCP/TLS relay capability/port, and `hub-key`, `request`, `lookup`, and `join` fall back to TLS automatically when UDP is blocked.
- Redundant backup hub support (`--backup-hub`, `--backup-tcp-hub` / `BACKUP_HUB`, `BACKUP_TCP_HUB`) with authenticated primary-to-backup failover, live failback probing, and visible degraded-path status (`degraded`, `degraded_reason`, `active_hub`, `backup_hub`) across `status`, `status --json`, and `events --json`.
- Peer capability negotiation (`services`, `ping`, `tcp_relay`, `ipv6_inner`, `backup_hub`) with backward-compatible legacy handling (`capabilities_known`) and outdated-client diagnostics in `silphroad doctor`.
- Non-blocking local Unix control socket IPC (`$SILPHROAD_CONTROL_SOCK` / `/run/silphroad-client/control.sock`) serving instant `events --once`, live `events` push streaming on presence changes, and `status`, with automatic `.presence` fallback.
- Deterministic Road IPv6 ULA addressing (`fd73:<road48>::<slot>/64`) on managed TUN interfaces, per-slot source/destination validation, `.road` `AAAA` DNS responses, and scoped `SILPHROAD6` firewall rules.
- Operational polish: `silphroad report [--unredacted]` redacted diagnostics, `silphroad completion bash|zsh|fish`, `silphroad hub status|restart|update|backup|restore`, pre-flight prerequisite & CIDR route-conflict checks, post-start connectivity verification, and signed manifest verification with rollback in `silphroad update`.

### Changed
- Sub-250ms active direct-to-relay failover driven by RTT/jitter-aware adaptive probe timeouts, dynamic poll wakeups, and immediate `rtnetlink` roaming reevaluation.
- Event-driven service offer publication (`SIGUSR1` via `signalfd4`) and zero-allocation hub relay authorization (`state.can_relay`), plus active-slot tracking to eliminate idle 254-slot scans.
- Raised tunnel transport MTU to `1360` so full 1280-byte IPv6 packets forward cleanly over the mesh.

## [0.3.0] - 2026-12-26

### Added
- `silphroad doctor [PEER]` checks local health and peer visibility. `silphroad ping PEER` measures encrypted round trips over the direct or relay path without ICMP.
- Versioned local JSON snapshots (`api_version: 1`) for `status --json`, `services --json`, and hub `devices --json`, plus read-only `silphroad events --json [--once]` NDJSON change notifications.
- Everyday Road workflows: `create`, `hub init`, `invite`, `join` (signed expiring invitations with pinned hub key, Road ID, and explicit approval), `repair`, `update --rollback` (SHA-256 and ELF64 verified), `switch`, `leave`, and `uninstall`.
- Encrypted TCP relay fallback with automatic migration back to healthy UDP, per-route Path MTU discovery/fallback, and IPv6 hub and peer endpoints.
- Adaptive direct-path probing with per-peer RTT/jitter tracking, subsecond active direct-to-relay failover, bounded UDP/TUN packet draining with telemetry, and Linux `rtnetlink` roaming recovery.
- Persistent managed TUN interfaces (`TUNSETPERSIST`) across daemon restarts and updates, with verified Road-ownership cleanup on explicit `down`, `leave`, and `uninstall`.
- Fresh CLI installs remember GitHub Releases for `update` and `update --check`. Administrators can select GitHub with `sudo silphroad update --set-url --github`.
- Pass a hub to the GitHub installer to start interactive enrollment immediately after installation.
- Run `silphroad` for a default overview showing active peer paths, latency, services, and device totals; `silphroad status --watch` for live changes; or `silphroad logs` to inspect the system journal.

## [0.2.1] - 2026-12-24

### Added
- Standalone Linux preview: owner-signed offline enrollment, per-device permissions, direct IPv4 mesh and local `.road` DNS without a hub. Membership updates require manual transfer.

### Fixed
- Release checks now validate the current changelog section instead of requiring wording from v0.1.0. This release includes the changes from the unpublished v0.2.0 tag.
- Managed firewall setup no longer requires `xt_conntrack`. When the reply exception cannot be installed, host policy handles replies and scoped service rules remain in force.

## [0.1.0] - 2026-12-24

### Added
- Managed Linux clients register matching service listeners, manage tunnel-only firewall exceptions, and advertise services to permitted peers over encrypted sessions. `silphroad services` lists remote services. Root can customize or disable management in `/etc/silphroad/firewall.conf`.
- **WireGuard/Noise IKpsk2 point-to-point tunnel**: Noise IKpsk2 handshakes, WireGuard AEAD data transport with bounded sliding replay windows, key rotation, pinned Linux TUN peers, and kernel WireGuard interoperability.
- **Managed Roads & policy**: Persistent Road membership supporting up to 254 member slots, directed per-pair access grants, expiring managed tunnel maps, live lease renewal, rollback, and withdrawal.
- **Multi-peer mesh with NAT traversal & UDP relay**: UDP Road coordinator hub, remote invitation redemption over a pinned hub channel, STUN endpoint discovery, direct path probing with automatic UDP relay fallback, and outage recovery.
- **Standalone Sapphire dashboard**: Self-contained executable serving the web UI, self-hosted fonts and icons, session-based authentication with CSRF protection, live peer presence, ETag caching, and pinned client downloads.
- **Interactive onboarding & operator control socket**: Interactive Linux `up`, `status`, `down`, `logout`, and named hub administration backed by a socket-activated local operator controller (`SO_PEERCRED`) and one-time operator installation.
- **Automatic `.road` DNS & zero-friction `silphroad ssh`**: Pure-Hydro Road directory codec, Ed25519 SSH key synchronization, local `.road` DNS responder with safe read-only `/etc/hosts` fallback, and `silphroad ssh` peer access.
- **Local client restart**: `silphroad reup` for cleanly restarting local mesh clients.
- **Versioned release & update lifecycle**: Canonical `VERSION` file, reproducible build-time version metadata generation (`scripts/gen_version.sh`), and release artifact packaging (`scripts/release.sh`).
