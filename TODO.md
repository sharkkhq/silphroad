# Silph Road wishlist

The goal: reach another device by name without knowing how the network works or depending on a Silph Road cloud service. These are proposed priorities, not release commitments. See the [guide](GUIDE.md) for what works today and the [changelog](CHANGELOG.md) for what shipped.

## Next: everyday usability

- [x] **Diagnose a connection.** `silphroad doctor [peer]` checks the running version, TUN, routes, DNS, firewall capabilities, hub, peer path and advertised services. Separate observed failures from possible causes and suggest the next action. For Abra, distinguish an outdated client from a missing advertisement or an unreachable listener.
- [x] **Measure the Road itself.** `silphroad ping <peer>` reports authenticated round-trip time and direct or relayed path without relying on ICMP. Show path changes and timeouts.
- [x] **Make status useful at a glance.** Show status and services with no arguments. Add `status --watch`, `logs --follow` and `logs --since`.
- [x] **Share diagnostics safely.** `silphroad report [--unredacted]` generates a diagnostic bundle that excludes secrets and redacts identifying details by default.
- [x] **Remember the update source.** Persist GitHub or the originating dashboard at install time under root control. Make `update` and `update --check` work without flags and preserve explicit administrator choices.
- [x] **Make upgrades recoverable.** Retained previous binary, `update --rollback`, signed manifest verification against a trusted release key, and post-restart connectivity confirmation with automatic rollback are shipped. Future: opt-in automatic updates, staggered checks, release notes, dashboard notices and release channels.
- [x] **Install and join.** Accept an optional hub in the README one-liner while keeping verification and approval interactive.
- [x] **Complete the install lifecycle.** `repair`, `leave`, `uninstall` (keeping identity unless `--purge`), pre-flight prerequisite and route-conflict checks, and post-start connectivity verification in `up`/`repair` are shipped.
- [x] **Provision a hub in one command.** `hub init`, `status`, `restart`, `update` (with pre-upgrade backup and rollback), `backup` and `restore` are shipped while retaining low-level commands.
- [x] **Support scripts.** Document stable `--json` output for status, devices, services and `events --json [--once]` so Abra need not parse terminal text.
- [x] **Shell completion.** `silphroad completion bash|zsh|fish` provides Bash, Zsh and Fish completion for commands, peers, services and profiles.

**First end-to-end check:** install on two clean machines, join by hostname, approve, find Abra, interrupt the connection, diagnose it, recover and update without editing configuration files.

## Reliable connectivity

- [x] **Eliminate unnecessary idle TCP fallback and stale path metrics.** UDP-to-TCP fallback is based on unanswered authenticated probes rather than idle silence, and active-path RTT/jitter is reported separately from direct-path probes so relay routes never display stale direct latency.
- [x] **Complete restrictive-network connectivity.** Real TLS 1.3 on TCP 443, relay capability advertisement during enrollment, enrollment/hub discovery with UDP completely blocked, and automated UDP-blocked integration tests are shipped.
- [x] **Sub-250ms active failover and roaming.** RTT/jitter-aware active failover, warm relay delivery during direct revalidation, PMTUD, Linux `rtnetlink` roaming, redundant backup hub failover/failback (`--backup-hub` / `--backup-tcp-hub`), and visible degraded-path status are shipped.
- [x] **Event-driven local discovery and lower idle overhead.** Local path changes, service offers (`SIGUSR1`), and instant local Unix control socket IPC (`events --once` / streaming `events` / `status`) are shipped; periodic route ticks track active routes and relay checks avoid per-packet map allocations.
- [x] **IPv6 inside a Road.** IPv6 hub/peer endpoints, deterministic Road ULA `/64` (`fd73:<road48>::<slot>/64`) TUN addressing, 1280-byte inner IPv6 forwarding with source-slot validation, DNS `AAAA` records, and managed `SILPHROAD6` firewall rules are shipped.
- [x] **Negotiate peer capabilities.** Backward-compatible peer capability bitmask negotiation (`services`, `ping`, `tcp_relay`, `ipv6_inner`, `backup_hub`) is surfaced in `status --json`, `events --json`, and `silphroad doctor` to distinguish outdated clients from unavailable services.

## Independent Roads

- [ ] **Standalone invitations and pairing.** Managed `create`, `invite` and `join` with signed expiring invitations and pinned hub keys are shipped; still needed: replace manual standalone package transfers with offline/local pairing and explicit approval.
- [ ] Replicate signed per-device membership views, including revocations and offline catch-up. Reject rollback, surface conflicting revisions and explain when disconnected devices can still use stale permissions.
- [ ] Add LAN discovery, peer introductions, NAT traversal and optional rendezvous and relay services with no membership authority.
- [ ] Bring boot persistence, operator controls, DNS integration, verified SSH, Abra, firewall management and version reporting to standalone mode.
- [ ] Add encrypted owner backups, authority rotation, ownership transfer and recovery without silently restoring revoked members.

**Acceptance:** disconnect the internet, power off the owner and restart the remaining devices. They should rediscover each other and use DNS, SSH, Abra and file transfers without a server.

## Sharing

- [ ] `send`, `inbox` and `receive` for encrypted, resumable files and directories. Require receive permission, verify integrity, enforce storage limits, handle filenames safely and notify recipients.
- [ ] `share <port>` for Road-only access to localhost apps. Add names, peer allowlists, persistent shares, `shares` and `unshare`. Clean up temporary shares on exit. Explore private HTTPS before considering public exposure.

## Networking

- [ ] **Configurable subnets and concurrent Roads.** Profile `switch` is shipped; still needed: configurable subnets, route-conflict detection before activation, and isolated DNS, SSH trust and firewall state for concurrent Roads.
- [ ] Subnet routers for devices that cannot run Silph Road. Require administrator approval and client opt-in for advertised routes.
- [ ] Explicit exit-node selection and `exit off`. Restore local routing and DNS predictably on disconnect.

## Administration

- [ ] **Portable invitations and QR/deep links.** Managed signed invitations with pinned hub identity and expiration are shipped; still needed: QR codes and deep links while keeping device approval separate.
- [ ] Groups, tags and dashboard policy presets. Bind service permissions to device identity, not reusable IP addresses. Scope SSH grants to destination users.
- [ ] Guest expiry, device ownership, key rotation, quarantine, delegated administrators and an audit history for logins and policy changes.

## Desktop and mobile

- [ ] Native Linux tray controls for connectivity, devices, shares, transfers, SSH and updates without a bundled browser.
- [ ] Full Windows client, then Android, macOS and iOS. Reuse the networking core with native platform adapters.

## Release quality

- [ ] Automate release preparation, pin Sapphire for reproducible releases and keep a separate latest-Sapphire compatibility job.
- [x] Smoke-test the README installer against both packaged clients before publication.
- [ ] Cover mixed hub/client versions, upgrades, downgrades, rollback and kernels with and without `xt_conntrack`.
- [ ] Track idle CPU, memory, control traffic, reconnection time and throughput across Road sizes. Exercise partitions, long outages and crash recovery.
- [ ] Version the guide with releases. Define compatibility guarantees and complete an independent security audit before 1.0.
