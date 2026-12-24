# Changelog

All notable changes to Silph Road will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Managed Linux clients register matching service listeners, manage tunnel-only firewall exceptions, and advertise services to permitted peers over encrypted sessions. `silphroad services` lists remote services. Root can customize or disable management in `/etc/silphroad/firewall.conf`.

## [0.1.0] - 2026-12-24

### Added
- **WireGuard/Noise IKpsk2 point-to-point tunnel**: Noise IKpsk2 handshakes, WireGuard AEAD data transport with bounded sliding replay windows, key rotation, pinned Linux TUN peers, and kernel WireGuard interoperability.
- **Managed Roads & policy**: Persistent Road membership supporting up to 254 member slots, directed per-pair access grants, expiring managed tunnel maps, live lease renewal, rollback, and withdrawal.
- **Multi-peer mesh with NAT traversal & UDP relay**: UDP Road coordinator hub, remote invitation redemption over a pinned hub channel, STUN endpoint discovery, direct path probing with automatic UDP relay fallback, and outage recovery.
- **Standalone Sapphire dashboard**: Self-contained executable serving the web UI, self-hosted fonts and icons, session-based authentication with CSRF protection, live peer presence, ETag caching, and pinned client downloads.
- **Interactive onboarding & operator control socket**: Interactive Linux `up`, `status`, `down`, `logout`, and named hub administration backed by a socket-activated local operator controller (`SO_PEERCRED`) and one-time operator installation.
- **Automatic `.road` DNS & zero-friction `silphroad ssh`**: Pure-Hydro Road directory codec, Ed25519 SSH key synchronization, local `.road` DNS responder with safe read-only `/etc/hosts` fallback, and `silphroad ssh` peer access.
- **Local client restart**: `silphroad reup` for cleanly restarting local mesh clients.
- **Versioned release & update lifecycle**: Canonical `VERSION` file, reproducible build-time version metadata generation (`scripts/gen_version.sh`), and release artifact packaging (`scripts/release.sh`).
