# Silph Road wishlist

The goal: reach another device by name without knowing how the network works or depending on a Silph Road cloud service. These are proposed priorities, not release commitments. See the [guide](GUIDE.md) for what works today and the [changelog](CHANGELOG.md) for what shipped.

## Next: everyday usability

- [x] **Diagnose a connection.** `silphroad doctor [peer]` checks the running version, TUN, routes, DNS, firewall capabilities, hub, peer path and advertised services. Separate observed failures from possible causes and suggest the next action. For Abra, distinguish an outdated client from a missing advertisement or an unreachable listener.
- [x] **Measure the Road itself.** `silphroad ping <peer>` reports authenticated round-trip time and direct or relayed path without relying on ICMP. Show path changes and timeouts.
- [x] **Make status useful at a glance.** Show status and services with no arguments. Add `status --watch`, `logs --follow` and `logs --since`.
- [ ] **Share diagnostics safely.** Add a diagnostic `report` that excludes secrets and redacts identifying details by default.
- [x] **Remember the update source.** Persist GitHub or the originating dashboard at install time under root control. Make `update` and `update --check` work without flags and preserve explicit administrator choices.
- [ ] **Make upgrades recoverable.** Verify signed manifests against a trusted release key, retain the last working binary, check connectivity after restart and support `update --rollback`. Then add opt-in automatic updates, staggered checks, release notes, dashboard notices and stable, preview and nightly channels.
- [x] **Install and join.** Accept an optional hub in the README one-liner while keeping verification and approval interactive.
- [ ] **Complete the install lifecycle.** Check prerequisites and route conflicts before changing the system. Preserve key verification and approval. Add repair and uninstall that clean up integrations but keep identity unless `--purge` is explicit.
- [ ] **Provision a hub in one command.** `hub init` sets up state, keys, policy and boot services, with optional dashboard and local device enrollment. Add status, restart, update, backup and restore. Back up before upgrades and retain low-level commands.
- [x] **Support scripts.** Document stable `--json` output for status, devices and services so Abra need not parse terminal text.
- [ ] **Shell completion.** Add Bash, Zsh and Fish completion for commands, peers, services and profiles.

**First end-to-end check:** install on two clean machines, join by hostname, approve, find Abra, interrupt the connection, diagnose it, recover and update without editing configuration files.

## Reliable connectivity

- [ ] Fall back from direct UDP to relayed UDP to TLS on TCP 443. Preserve end-to-end encryption and return to direct paths when available. Test with UDP completely blocked.
- [ ] Recover promptly after suspend, Wi-Fi changes and NAT remapping. Add adaptive keepalives, path MTU discovery, redundant relays and visible degraded status.
- [ ] Support IPv6 endpoints, then IPv6 traffic inside a Road.
- [ ] Negotiate peer capabilities so older clients can be distinguished from unavailable services.

## Independent Roads

- [ ] Replace manual package transfers with `create`, `invite` and `join`. Support expiring single-use invitations, local pairing, explicit approval and offline enrollment.
- [ ] Replicate signed per-device membership views, including revocations and offline catch-up. Reject rollback, surface conflicting revisions and explain when disconnected devices can still use stale permissions.
- [ ] Add LAN discovery, peer introductions, NAT traversal and optional rendezvous and relay services with no membership authority.
- [ ] Bring boot persistence, operator controls, DNS integration, verified SSH, Abra, firewall management and version reporting to standalone mode.
- [ ] Add encrypted owner backups, authority rotation, ownership transfer and recovery without silently restoring revoked members.

**Acceptance:** disconnect the internet, power off the owner and restart the remaining devices. They should rediscover each other and use DNS, SSH, Abra and file transfers without a server.

## Sharing

- [ ] `send`, `inbox` and `receive` for encrypted, resumable files and directories. Require receive permission, verify integrity, enforce storage limits, handle filenames safely and notify recipients.
- [ ] `share <port>` for Road-only access to localhost apps. Add names, peer allowlists, persistent shares, `shares` and `unshare`. Clean up temporary shares on exit. Explore private HTTPS before considering public exposure.

## Networking

- [ ] Configurable subnets and managed or standalone profiles with `roads` and `switch`. Detect route conflicts before activation. Isolate DNS, SSH trust and firewall state before allowing concurrent Roads.
- [ ] Subnet routers for devices that cannot run Silph Road. Require administrator approval and client opt-in for advertised routes.
- [ ] Explicit exit-node selection and `exit off`. Restore local routing and DNS predictably on disconnect.

## Administration

- [ ] Portable managed invitations with pinned hub identity, expiration, QR codes and deep links. Keep device approval separate.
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
