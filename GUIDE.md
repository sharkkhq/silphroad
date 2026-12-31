# Silph Road technical guide

[Quick install](README.md#install) · [Start a hub](#connect-a-device) · [Firewall](#inbound-connections-on-linux) · [DNS and SSH](#road-dns-and-ssh) · [Dashboard](#dashboard-and-one-command-installation)

A self-hosted private mesh in Sapphire and Hydro. A **Road** is one private network. **Link** is the peer transport, usable without a Road or an account.

**Status: experimental Linux x86-64 and ARM64 mesh with IPv4 tunnel routing.** A self-hosted hub handles remote enrollment, expiring peer maps, UDP hole punching and encrypted relay fallback. Hub and peer UDP endpoints may be IPv4 or IPv6; TCP is an optional hub fallback. Each node uses one TUN and one UDP socket. Static two-host tunnels also interoperate with Linux WireGuard. The mesh protocol is specific to Silph Road, not Tailscale or DERP. Not audited for production use.

Interactive terminals show color, icons and progress during longer operations. Use `NO_COLOR=1 silphroad status` for plain text. Redirecting or piping output also disables these effects.

## Build

Requires the [Sapphire](https://github.com/sharkkhq/sapphire) toolchain (`sapphire` + `hydro`). Fetch the latest release into a local directory with:

```sh
python3 scripts/fetch_sapphire.py --out .sapphire --allow-main-fallback
export SAPPHIRE_ROOT="$PWD/.sapphire"
```

`SAPPHIRE_ROOT` works with both prebuilt Sapphire release bundles (`bin/sapphire`, `bin/hydro`) and local Sapphire source checkouts (`sapphire`, `hydro`; defaults to `~/Sharkk/sapphire` or `../sapphire`).

```sh
make road    # Road policy, maps and local storage
make link    # DERP, transport and peer modules
make node    # native build/silphroad (override with ARCH=aarch64 or ARCH=x86_64)
make dashboard # x86-64 only; includes the client and web assets
make check   # strict Sapphire contract/safety checks (sysv_x64 + aapcs64)
make preview # local dashboard with disposable sample devices
make test    # offline suite, no privileges needed
make ci-test # offline unit tests for CI, fetcher and release scripts
make dashboard-test       # HTTP API with real Road state (test tools: Node.js 22+, flock)
make release-artifacts-all # unified multi-arch dist/ (x86_64 + arm64 + dashboard + SHA256SUMS)
make up-integration       # isolated interactive onboarding, service restart, live traffic and removal (nft, systemd-analyze)
make operator-integration # quick install and non-root onboarding (also needs --map-auto subuids/subgids, setpriv, script, systemd-socket-activate)
make firewall-integration # managed inbound rules and TCP/UDP traffic under default-deny INPUT (iptables)
make dns-ssh-integration  # live UDP DNS, PTR, /etc/hosts fallback, operator SSH boundary and real OpenSSH over the Road
make install-integration  # isolated installer, hub and TUN; requires Node.js, systemd-analyze, systemd-ask-password, curl, script
make update-integration   # live MSG_VERSION sync, update validation, rollback safety and operator update boundary
make mesh-integration                       # hub, three nodes, NAT, relay, expiry and recovery
make tun-persistence                        # live TCP and stable TUN across two-peer client restarts
make standalone-integration                 # signed views, three direct peers, owner-offline restart
make windows-test                           # Windows x64 Link tests; see tests/windows/README.md
make integration                            # two static Silph Road nodes
MANAGED=1 make integration                  # renewal, expiry, rollback and withdrawal
KERNEL_PEER=1 make integration              # Linux WireGuard responder
KERNEL_PEER=1 KERNEL_DIAL=1 make integration # Linux WireGuard initiator
```

Integration uses isolated user, mount and network namespaces, `/dev/net/tun`, `ip` and `ping`. Mesh tests also need `nft`, `ss`, bridge and NAT support. Kernel peer runs need `wg` and kernel WireGuard support. The executable needs no Go or C runtime.

## Standalone mesh (offline preview)

Use this for Linux devices with stable, mutually reachable IPv4 UDP endpoints, for example on a LAN. No hub, internet, or running owner is required for traffic. This preview uses manual, confidential file transfer, not automatic pairing or synchronization. Managed Roads still require a hub and expiring leases.

Start in **separate private directories** (`mkdir -m 700`) for the owner and each device. Commands use the current directory as the profile. Keep `authority.db` private and backed up: it contains the Ed25519 signing seed and membership database. Never give it to a device. Even the owner's own device needs a separate client profile.

```sh
# Owner directory: create once. `standalone owner` prints the same public key later.
silphroad standalone create

# Each device directory: verify OWNER_PUB with the owner first.
silphroad standalone request OWNER_PUB
# Returns DEVICE_PUB. Keep device.key private; repeat to print the same key.

# Owner: verify each device key out of band and supply its reachable UDP endpoint.
silphroad standalone approve desktop 192.168.1.20:51820 DESKTOP_PUB
silphroad standalone approve laptop 192.168.1.21:51820 LAPTOP_PUB
silphroad standalone devices
silphroad standalone export desktop > desktop.view
silphroad standalone export laptop > laptop.view

# Transfer only the corresponding view to each device. On the laptop:
silphroad standalone import laptop.view
sudo silphroad standalone run 51820
```

Run in the foreground on each device, using the port approved for that device. Allow inbound UDP on that port and configure host firewall policy for the TUN separately. The client checks `10.10.0.0/24` for conflicts. Stop with Ctrl-C; restart with the same `run` command. Use the addresses printed by `devices`. The standalone client answers `.road` DNS queries at `127.53.10.10:53` (fallback `:5354`) using the signed device names. It does not modify `/etc/hosts` or your system resolver.

Approval grants mutual access to all existing members. Change a pair with `standalone deny desktop laptop` or `standalone allow desktop laptop`; use `standalone remove laptop` to remove a member. Removed slots and keys are retired rather than recycled (254 lifetime assignments in this preview). Rejoining requires a fresh device profile. **After each change, export fresh views for all remaining devices, stop their clients, import and restart.** Until updated, disconnected or stale clients retain their previous permissions indefinitely. Views are signed, not encrypted. Import checks the pinned owner, recipient key, assigned slot, revision and digest against `device.key`. Re-import the latest signed view to repair a missing or damaged `membership` file. Never restore a stale `device.key` or `authority.db`: there is no external rollback counter or recovery authority.

## Connect a device

Use the same build on the hub and devices. Put `build/silphroad` on your PATH, for example with `sudo install -m755 build/silphroad /usr/local/bin/silphroad`. Allow UDP 51800 to the hub, synchronize clocks, and keep `10.10.0.0/24` free on the devices.

**Quick setup (new managed hub):** as the unprivileged hub owner, choose a hostname or IPv4 endpoint the devices can reach. The default is the machine hostname on UDP 51800.

```sh
SILPHROAD_HUB=hub.example.org:51800 silphroad hub init --dir office --name office
cd office
silphroad invite --ttl 3600
silphroad hub 0.0.0.0:51800 < hub.key
```

`silphroad create office` is the same initializer in the current private (0700) directory. It creates a random Road ID with policy `all`, `hub.key`, a separate private `invite.key`, `hub.info` and a reviewable `silphroad-hub.service`. Back up the directory. To run at boot instead of in the foreground, review the absolute paths and user, install the unit in `/etc/systemd/system`, reload systemd and enable it with `systemctl enable --now silphroad-hub.service`.

Run `invite` in this directory; `SILPHROAD_HUB` can override the advertised endpoint. Send the token over a **trusted channel**. It is a signed connection descriptor, not a bearer grant: the signature binds the name, endpoint, Road ID, expiry and hub key, but the signer travels with the token and cannot prevent wholesale substitution. `sudo silphroad join TOKEN` checks expiry (default lifetime one hour) at import and pins the key and Road ID. It waits for the normal **explicit approval** below. Expiration does not revoke a registered device or pending request. Resume an interrupted registration with `silphroad up`.

**Low-level alternative for a new hub**, as an unprivileged user in a private directory:

```sh
umask 077
silphroad road init 42 all
silphroad genkey > hub.key
silphroad pubkey < hub.key      # give this public key to users over a trusted channel
silphroad hub 0.0.0.0:51800 < hub.key
```

**Existing hub:** back up `road.db` and `hub.key`, update the dashboard and hub together, and restart them in the original directory. Do not initialize again or change keys. `silphroad road policy all` lets each newly approved device connect to every already approved device, including invitation-based devices. Use `manual` instead for explicit grants. Policy changes never rewrite existing pairs. Older Roads stay manual unless you opt in. `road init ID manual` and `road init ID all` start with all addresses available; legacy `road init ID` reserves the first two for invitations.

**On the new device:** use the [one-line installer](README.md#install) or install your local build as shown below. Skip `install` if you already ran the one-liner. If you supplied a hub to the installer, it runs `up` for you in the same terminal.

```sh
sudo ./build/silphroad install    # once, or sudo ./silphroad install after downloading
silphroad up jumpgate             # or: silphroad up 74.208.170.85
```

`install` copies the executable to `/usr/local/bin/silphroad` and authorizes one local operator, by default the user who invoked sudo. Use `sudo silphroad install USER` to change operators. Installing over an existing interactive client preserves its identity and running tunnel. Run `silphroad reup` to switch a running tunnel to the new build (or restart it locally without contacting the hub). While waiting for approval, interrupt `up` with Ctrl-C before issuing another command that changes state. Only grant this role to someone you trust to disconnect the machine, change hubs and delete the local identity. Root can still run the client commands directly without installing the socket.

Hostnames use the system IPv4 resolver; use `HOST:PORT` for a nonstandard port. **Compare the entire hub key** against the administrator's copy or the trusted HTTPS dashboard before typing `yes`. Discovery alone cannot authenticate a server. The client pins that key, creates its own private key locally, and shows its public key. Leave the terminal open.

**In another terminal on the hub, as the user running it:**

```sh
silphroad devices
silphroad approve workstation
```

`devices`, `approve` and `remove` use `road.db` in the current directory first. Otherwise they look for a single running `silphroad hub` owned by your user via Linux `/proc`. For multiple hubs, a stopped hub or a restricted `/proc`, select the directory explicitly: `silphroad --dir /path/to/road approve workstation`. Use the directory containing `road.db`, not the executable. Other `road` commands still operate in the current directory.

Compare the displayed key with the one on the device before confirming, or refresh the dashboard and approve there. Hostnames are self-reported labels, not proof of identity. The hub verifies possession of the key over an encrypted join session. A pending device cannot receive maps or relay traffic. Its reservation expires after ten minutes; retry `up` with the same key if needed. A Road allows 32 simultaneous interactive reservations and four new reservations per source bucket per minute, with separate per-source and global packet budgets. Shared addresses or hash collisions can share a limit. Invitations are never displaced. The hub itself is not a peer unless you run `up` there too, using a separate device identity.

**After approval:** systemd starts `silphroad-client.service` and enables it for boot. `silphroad status` reports the local address, DNS resolver status, recent hub connectivity and active peers by name, address and path. `silphroad reup` refreshes the local client binary/unit and restarts `silphroad-client.service` locally without re-contacting the hub. `silphroad down` stops and disables the tunnel without forgetting the identity; `silphroad up` resumes it. `silphroad logout` removes the tunnel service, SSH drop-ins and local identity but leaves the CLI and operator access installed. To revoke access or dismiss a pending request, run `silphroad remove workstation` on the hub (`@0` selects slot 0 for unnamed devices). Removal clears grants in both directions; outstanding maps can remain valid for up to 30 seconds. `devices` reports **Connected** only with recent hub traffic; **Approved** alone makes no reachability claim.

### Inbound connections on Linux

**Local profiles (sudo):** `silphroad leave` disconnects and archives the active identity and assignment under `/var/lib/silphroad/profiles/NAME` (`default` for the original `up HOST` flow). Join a different Road, then `silphroad switch NAME` saves the current profile and restores the selected one, restarting an approved client. Re-enable incoming SSH explicitly on a different Road. `leave --purge` deletes only the active profile. None of these commands revoke membership at the hub.

`sudo silphroad repair` runs doctor, checks private permissions and the device key, refreshes the client unit, and clears stale runtime files and restarts an enabled but inactive client. It does not enable a deliberately disabled service. `sudo silphroad uninstall` removes client and operator units, installed client binaries and SSH integrations but retains device state. Add `--purge` to delete active and saved device identities. Hub directories are separate and are not uninstalled.

With a fresh connection report, `silphroad` shows hub connectivity, online peers, Direct/Relay paths, measured RTT and advertised services. The count covers known remote devices in the local directory and active unnamed peers, not every member on the hub. Use `status` for diagnostics.

**Service discovery:** run `silphroad services` to list `ADDRESS NAME PROTOCOL PORT` from active peers. `silphroad status` reports local exceptions and registered listeners. Interactive clients exchange advertisements over existing encrypted peer sessions, including relayed paths. The hub does not need upgrading. Discovery is informational, not a substitute for application authentication.

After `sudo silphroad install` and `silphroad reup`, **Abra registers by binding TCP 7742 on the exact Road IPv4 address as the installed operator**. No Abra extension is required. Applications can also call `silphroad register abra` after binding for immediate registration and confirmation. Only a preconfigured service with a matching listener can register; callers cannot request arbitrary ports. The client checks Linux socket tables every two seconds outside the packet loop, restores registrations on restart and removes exceptions when the listener disappears. Wildcard, loopback and other users' sockets do not register. This matches a UID and endpoint, not an executable; any process with the same UID can provide that service.

The service inserts temporary INPUT rules **before UFW**, only on its own `srN` interface. IPv4 matches `10.10.0.0/24` to the exact Road address. When `ip6tables` and `ip6tables-restore` are available, IPv6 applies the same policy between Road addresses in `fd73::/16`, including per-peer service restrictions. On kernels without `xt_conntrack`, the client warns and leaves replies to host policy instead of opening broad inbound ports. Defaults otherwise accept replies, ping and, after `silphroad ssh enable`, TCP 22. Other traffic follows host policy. There is no forwarding or persistent UFW edit. `iptables` and `iptables-restore` (including iptables-nft) are required for automatic rules; independent native nftables chains can still drop traffic. Standalone `client`, `mesh` and static tunnel commands leave the firewall alone.

**Custom policy:** create `/etc/silphroad/firewall.conf` as root (not group/world writable). Each `service NAME PROTOCOL PORT UID PEERS` entry registers a listener. Use a lowercase name of up to 32 letters, digits or hyphens, your numeric `id -u`, and either `all` or a comma-separated list of Road IPv4 addresses. For example:

```text
service abra tcp 7742 1000 10.10.0.4,10.10.0.5
service sync udp 53317 1000 all
tcp 22
```

Each service name and protocol/port pair must be unique. The service list fits one 1,200-byte encrypted payload (4-byte header, then 4 bytes plus each name). Active listeners are advertised every three seconds and expire after nine seconds without refresh. Only the listed peers can discover and reach a restricted service. Road grants still apply. **Policies follow addresses, not device identities**: review them before reassigning a slot. Plain `tcp PORT` and `udp PORT` entries are static exceptions without discovery. A custom file replaces the default ports, including automatic SSH. Use `off` alone to disable management. Run `sudo silphroad firewall apply` to reload, including after an external firewall reset. `sudo silphroad firewall status` shows current rules. systemd cleans up on stop or failure. New invitation installs support static rules; listener tracking and discovery require the interactive client.

### Road DNS and SSH

Connected service clients automatically receive permitted device names and SSH public keys over the authenticated hub channel:

- **Automatic DNS (`.road` and reverse PTR):** the client runs a local authoritative UDP DNS responder on `127.53.10.10:53` (fallback `:5354`). When `systemd-resolved` is active, it configures split DNS on the tunnel interface (`road` search/routing domain and `~0.10.10.in-addr.arpa`, `DefaultRoute=no`) so `ping jumpgate.road`, `ssh jumpgate.road`, and bare names resolve without disturbing internet DNS or Tailscale. On systems without `systemd-resolved`, it maintains a `# BEGIN SILPHROAD` block in `/etc/hosts` and removes it on stop/disconnect. Revoked peers are removed from DNS.
- **Verified Road SSH (`silphroad ssh`):**
  - **Accept incoming SSH over the Road (opt-in per node):** run `silphroad ssh enable` (no sudo needed after `silphroad install`; authorizes the local operator only, scoped strictly to `Match Address 10.10.0.0/24` in `/etc/ssh/sshd_config.d/50-silphroad.conf`, with per-peer `from="10.10.0.x"` IP-pinned keys in `/run/silphroad-client/authorized_keys`). Disable with `silphroad ssh disable`.
  - **Connect effortlessly:** run `silphroad ssh jumpgate` (or `silphroad ssh user@jumpgate [cmd...]`). It resolves Road names directly, ensures `~/.ssh/id_ed25519` exists and publishes its public key to the hub, and verifies the peer's host key via `/run/silphroad-client/known_hosts` with zero manual `ssh-copy-id` or host-key prompts. Plain `ssh jumpgate.road`, `scp`, and `rsync` also pick up `/run/silphroad-client/known_hosts` automatically via `/etc/ssh/ssh_config.d/50-silphroad.conf`.
  - **Connection loss:** `silphroad ssh` and the installed `*.road` OpenSSH defaults allow 10 seconds to connect and check an unresponsive peer every 5 seconds. After three unanswered keepalives, OpenSSH exits to your local shell. Healthy idle sessions stay open. To disconnect immediately in an interactive session, press Enter, then type `~.`. Override defaults with `-o` before the destination.
  - **Inspect SSH status:** run `silphroad ssh status`.

The systemd socket `/run/silphroad-control.sock` (0600) starts a short-lived root handler per command. Both ends verify the peer UID. Only `up`, `reup`, `down`, `status`, `ping`, `logout`, `register` (preconfigured listeners), `update` (pinned source), `update-check`, `ssh-enable` (strictly for the operator's own UID), `ssh-disable`, and `ssh-key` (validated Ed25519 public key) are accepted; hub administration stays separate. To revoke operator access without stopping the tunnel, run `sudo systemctl disable --now silphroad-control.socket`. Reinstall to enable it again.

Interactive setup uses Linux x86-64 or ARM64, root for installation, TUN, systemd, `/bin/sh`, standard utilities, `flock` and `getent` for hostnames. The shell integration is embedded in the executable; the tunnel needs no external helpers. State lives in `/var/lib/silphroad` (root only). One authenticated roster poll every five seconds replaces a request for each possible peer. Only individually validated maps authorize traffic. The assignment pins the version from the last `up`; later lease versions are tracked in memory. Use `silphroad logs` for service errors.

## Monitor a client

Run `silphroad` for a snapshot of the interactive client and services advertised by your peers. `silphroad status` and `silphroad services` remain available separately.

```sh
silphroad status --watch       # Refresh until Ctrl-C
silphroad logs --since '10 minutes ago'
silphroad logs --follow        # Stream new entries until Ctrl-C
```

Logs cover the interactive and invitation-based client units and use your existing system journal permissions. If you can't see system entries, ask an administrator to run `sudo silphroad logs` rather than granting general journal access.

### Troubleshoot a peer

```sh
silphroad doctor          # Start with local health
silphroad doctor laptop   # Check what this client knows about laptop
silphroad ping laptop     # Test the encrypted path, not the application
```

`doctor` runs as your user. It reports the last fresh hub and path observations, not a new handshake. With a peer name or Road IP, it checks the route and, for a named device, system DNS. If that peer advertises Abra over TCP and the route uses the Road tunnel, it attempts a three-second TCP connection without sending application data. This checks the listener, not pairing or authentication. Missing optional tools (`ip`, `getent`, Python 3 for TCP) leave their checks unknown. A version mismatch is local; missing advertisements alone cannot identify a remote client version.

`ping` sends four probes through the running managed client. Use the installed operator account or root (for an invitation install, `sudo /opt/silphroad/silphroad ping 10.10.0.2`). A successful Road ping means the peer answered over its authenticated tunnel. It doesn't mean Abra or SSH is listening. **Relay** is a working path through the hub, not an error. Ordinary `ping` can fail independently if the host firewall blocks ICMP. Update both clients before testing: older peers don't answer Road pings, even when other traffic works. The hub doesn't need an upgrade.

### JSON snapshots and local events for integrations

`status --json` and `services --json` include `api_version: 1` and, when published by the local client, `address`, `interface` and `road` (decimal ID string). `silphroad events --json --once` prints one NDJSON `snapshot` combining both objects at the top level, including `hub_transport` and nullable peer `rtt_ms`, `jitter_ms` and `path_mtu`. Omit `--once` to keep reading. Every half second the reader checks local runtime files; changes can coalesce. Each subsequent line is an invalidation such as `{"api_version":1,"event":"peer_changed"}`. Refresh status for `peer_changed` or `connectivity_changed`, services for `services_changed`. No network requests, control socket or write privileges are needed.

Use `--json` instead of parsing terminal output. On success stdout is one JSON object with no terminal styling. Check the exit code before parsing and ignore additional fields. Slots are zero-based; `address` is the corresponding Road IPv4 address. JSON is an interchange format, not a configuration file.

| Command | Fields |
| --- | --- |
| `silphroad status --json` | `software_version`, `protocol`, `service_version`, `hub_version`, `hub_connected`, `presence_fresh`, `dns` (`mode`, `address`, `port`), `peers`, `telemetry` (fresh reports) |
| `silphroad services --json` | `available`, `services` (each has `slot`, `address`, `name`, `protocol` (`tcp` or `udp`), and numeric `port`) |
| `silphroad [--dir PATH] devices --json` | Hub owner only: `id` and `version` as decimal strings, `policy`, `hub_online`, `presence_fresh`, `hub_version`, `members`, `invited` |

`peers` contains active sessions with `slot`, `address`, nullable `name`, and `path` (`direct` or `relay`). When measured, `rtt_ms` and `jitter_ms` describe the last direct probe round trip and smoothed variation. `telemetry` reports client-lifetime packet counts (`direct_tx`, `direct_rx`, `relay_tx`, `relay_rx`), nonblocking I/O (`udp_again`, `tun_again`, including normal drain completion), `udp_drops`, `tun_drops`, `path_failovers`, and the current number of `active_probes`. Join services to peers by `slot` within the same Road. A missing or stale connection report gives `presence_fresh: false` and no active peers, not proof that every peer is offline. Versions from other processes can be `null`. Service availability describes the directory, not a successful TCP connection.

## Versioning and updates

The canonical semantic version lives in `VERSION` (with release history in `CHANGELOG.md`). Builds generate `build/version.asm` via `scripts/gen_version.sh` embedding the SemVer, short commit (with `-dirty` on modified trees), full wire version (up to 40 bytes, `[A-Za-z0-9.+-]`), and protocol version.

- **Inspect versions:** run `silphroad version` (`--version`, `-V`, or `version --short`) and `dashboard --version` (`-V`, `version`).
- **Fleet visibility:** connected clients exchange `MSG_VERSION` with the hub. Run `silphroad status` on a device (reports CLI version, running service version mismatches requiring `silphroad reup`, and hub version mismatches) or `silphroad devices` on the hub. The dashboard exposes `GET /version.json` (unauthenticated, with `version`, `semver`, `commit`, `protocol`, and `linux_x86_64` SHA-256), includes `hub_version` and per-device `version` in `GET /api/road`, and flags outdated devices in the **Network** and **Devices** tabs.
- **Update clients:** Fresh `silphroad install` setups use GitHub Releases by default. The dashboard installer pins its HTTPS origin instead. Reinstalling does not change an existing or deliberately cleared source. The source belongs to the installation, not the device identity, so `logout` keeps it.
  - `silphroad update --check [HTTPS_ORIGIN|--github]` — read-only version check against the configured server (or an explicit `https://` origin / `--github`) without executing or modifying binaries.
  - `sudo silphroad update --set-url https://road.example.com` — pin an HTTPS update origin (stored root-only in `/var/lib/silphroad/update-url`, or written automatically to `/opt/silphroad/update-url` by `install.sh`). Clear with `sudo silphroad update --clear-url`.
  - `silphroad update` — authorized operators can update from the root-configured source (SHA-256 and version verified over TLS 1.2+, ELF/exec validation, atomic replacement, and automatic rollback if swap or service restart fails).
  - `sudo silphroad update --rollback` — restore the previous distinct binary retained after a successful update. The updater checks root-only `silphroad.prev` and its SHA-256 in the staging directory, validates ELF architecture and executable version, then replaces the installed copies and restarts active services. This does not roll back Road data.
  - `sudo silphroad update ./build/silphroad` — install a local binary directly (pass `--force` to bypass the `Already up to date` check and force a reinstall/restart).
  - `sudo silphroad update --github` — fetch the latest GitHub release once. On older installations, upgrade first, then run `sudo silphroad update --set-url --github` to remember GitHub for future checks and updates.
  - `silphroad reup` — restart `silphroad-client.service` locally after replacing the binary. Managed and automatic `client` modes preserve the TUN, address and route across daemon restarts and updates; `SILPHROAD_IFACE` can pin a Linux interface name (up to 15 ASCII letters, digits, `_`, `-` or `.`). `silphroad down`, `leave` and `uninstall` remove the persistent interface. Raw `mesh` can opt in with `--persist-tun`; `client` can opt out with `--no-persist-tun`.
- **Cut a release (CI/CD — GitHub & Gitea compatible):** add the `## [X.Y.Z]` heading to `CHANGELOG.md`, run `sh scripts/release.sh prepare X.Y.Z` to update `VERSION`, commit, tag `vX.Y.Z`, and push the tag (`git push origin main vX.Y.Z`). `.github/workflows/release.yml` verifies the tag against `VERSION` and `CHANGELOG.md`, builds and tests `x86_64` and `aarch64` (under `qemu-aarch64`), packages unified multi-arch `dist/` (`make release-artifacts-all`), and publishes all 6 assets idempotently via `scripts/publish_release.py` on either GitHub Actions or Gitea Actions. `.github/workflows/ci.yml` runs the same build, `make check`, `make test`, `make dashboard-test`, `make ci-test`, ARM64 QEMU verification, and dry-run release packaging on every push and PR.

## Dashboard and one-command installation

For design work, run `make preview` and open the printed `127.0.0.1` URL with the temporary admin login. Preview starts an isolated local loopback hub with sample devices (`jumpgate`, `workstation`, `macbook-pro`, and pending `field-laptop`) so live presence, approvals, permissions, policy toggling and invitations can be exercised (the preview invitation command is illustrative since preview serves loopback HTTP rather than HTTPS). Ctrl-C stops both processes and removes the temporary Road. Restart `make preview` after editing `dashboard/` to rebuild the embedded assets.

The dashboard manages **one existing Road**. Initialize it and start the UDP hub as below; skip manually creating invitations if using the dashboard. Run the dashboard as the Road owner (not root) in that same private directory. Run `make dashboard` in the source checkout. The static Linux x86-64 executable uses the same Road storage, lock and policy as the CLI and needs only the hub **public** key. It runs without Node.js, a separate client binary or a web asset directory. The UDP hub remains a separate process. Use a dedicated HTTPS hostname, not a URL subdirectory.

```sh
umask 077
# Once only; keep this password in a password manager.
openssl rand -hex 32 > admin.password
repo=/absolute/path/to/silphroad
hub_pub=$("$repo/build/silphroad" pubkey < hub.key)
"$repo/build/dashboard" https://road.example.com 192.0.2.1:51800 "$hub_pub" 8080 < admin.password
```

Replace both example addresses. The server binds only `127.0.0.1`; put an HTTPS proxy in front, e.g. this Caddyfile with DNS pointing to your VPS and TCP 80/443 open:

```caddyfile
road.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

Do not expose the Road directory, enable CORS or log request/response bodies or Cookie/CSRF headers. Restrict admin access at the proxy where possible. The static UI shell, vendored fonts, `GET /install.sh` and `GET /silphroad-linux-x86_64` are public; all Road data and mutations live behind authenticated `/api/*` endpoints. Rebuild and restart the dashboard after changing web assets, the installer or client. The dashboard hashes the embedded downloads at startup. Sign in on the web page with `admin` and the generated password to receive an `HttpOnly; SameSite=Strict; Secure` (`__Host-silph_session`) cookie and an in-memory CSRF token. Eight consecutive failed logins trigger a 30-second lockout. A dashboard administrator controls the whole Road.

Choose **Add device** to download the client and see the `up` command and hub key. For the separate, pre-provisioned invitation workflow:

1. Choose **Add device** → **Create invitation**. The dashboard picks a free address. Device numbers match the last part of the address (Device 1 is `10.10.0.1`, slot 0). Legacy `road init ID` reserves invitations for slots 0 and 1. Replacing an unused invitation invalidates its old code. Give the recipient the command and separate secret privately. Verify the command's hub public key independently.
2. Use Linux x86-64 with TUN and systemd (including `systemd-ask-password`). The bootstrap uses `sh`, curl and standard utilities including `sha256sum`; omit `sudo` if already root. Review the [inbound defaults](#inbound-connections-on-linux) first. The client checks for conflicting non-default IPv4 routes to `10.10.0.0/24` before enrollment and on each start. Linux allocates a free `srN` interface and UDP port; neither needs to be reserved. Review the command before running it as root. It verifies both SHA-256 digests, generates the private key locally, prompts without echo and installs `silphroad-mesh.service`. The hashes protect against changed downloads, not a compromised dashboard.
3. Choose **Refresh devices** and compare the **entire** public key printed by the client before approving. Under the manual policy choose **Manage** → **Allow connection** for each intended pair. **Remove access** reverses this. Each direction is saved separately; if interrupted, refresh and finish or remove the incomplete permission. Individual directions are under **Advanced network settings**. The service requests maps for every other slot every five seconds; the hub still enforces approval and directed grants. This costs more traffic than a manual short peer list. The roster reports stored state, not live reachability. The startup version floor is pinned at invitation time; newer floors are memory-only. Raise the version in the unit before restarting if required.

Inspect `systemctl status silphroad-mesh` and `journalctl -u silphroad-mesh`. A lost join reply may mean the hub already committed. Never delete `/opt/silphroad/node.key` or reissue blindly. Compare `/opt/silphroad/silphroad pubkey < /opt/silphroad/node.key` with the dashboard. If enrolled, review and install `/opt/silphroad/mesh.service` as `/etc/systemd/system/silphroad-mesh.service` if missing, then `systemctl daemon-reload && systemctl enable --now silphroad-mesh`. If not enrolled, retry the manual `join` below using that same key and a valid invitation. To stop the client, `systemctl disable --now silphroad-mesh`; revoke both grants independently on the Road.

### Management API

Sign in via `POST /api/login` (`{"username":"admin","password":"..."}`) over HTTPS to obtain the `__Host-silph_session` cookie and `csrf` token. Include the cookie on all `/api/*` requests and send `X-CSRF-Token` on every authenticated `POST` (including `POST /api/logout`). POST bodies are `application/json`, up to 4096 bytes. Supply only the listed fields. Slots are integers 0–253. Successful writes return `{}` unless noted. Errors return JSON `{error}` (400 invalid fields, 401 auth, 403 origin or CSRF, 409 policy conflict, 413 size, 415 content type, 429 login rate limit, 500 coordinator failure, 503 Road busy; retry after one second). Check state before retrying an uncertain mutation.

| Method and path | Input and result |
| --- | --- |
| `GET /api/session` | `{authenticated}` (plus `username` and `csrf` when signed in). |
| `POST /api/login` | `username`, `password` → sets `HttpOnly; SameSite=Strict; Secure` session cookie and returns `{authenticated, username, csrf}`. |
| `POST /api/logout` | Invalidates the current session and clears the session cookie. |
| `GET /api/road` | Supports `If-None-Match` / `ETag` (`304 Not Modified`). Returns `id` and `version` as decimal strings, `now` (Unix seconds), `hub`, `hub_key`, `hub_online`, `presence_fresh`, `policy` (`all` or `manual`), `invited` slot numbers and `members` with `slot`, optional `name`, `public_key`, `endpoint`, `approved`, `connected`, optional pending `expires`, `grants` (outgoing slot numbers). No secrets. |
| `POST /api/invite` | `slot` → `command`, `invitation` (shown once) |
| `POST /api/enroll` | `slot`, `public_key`, `endpoint` (IPv4:port), `invitation`; manual admin enrollment only. Installed clients use encrypted UDP `join`, never admin credentials. |
| `POST /api/approve` | `slot`, `public_key` |
| `POST /api/remove` | `slot`, `public_key` (rejects pending requests or removes approved devices) |
| `POST /api/policy` | `policy` (`all` or `manual`) |
| `POST /api/grant`, `POST /api/revoke` | `slot`, `peer` (directed) |
| `POST /api/map` | `slot`, `peer`, `ttl` (positive integer seconds) → `map` (base64 binary map for `managed`) |

Road creation and key management remain local CLI operations.

## Run a managed mesh with manual invitations

Use the same build everywhere. Choose an unused `10.10.0.0/24` on all hosts, synchronize clocks and allow inbound UDP to the hub. Use a **separate hub key per Road**, never a member key. In a new private directory on the coordinator:

```sh
umask 077
bin=/absolute/path/to/build/silphroad
road() { "$bin" road "$@"; }
road init 42
"$bin" genkey > hub.key
"$bin" pubkey < hub.key
for slot in 0 1 2; do road invite "$slot" > "invite.$slot"; done
"$bin" hub 0.0.0.0:51800 < hub.key
```

Give each node its own invitation file over a confidential channel. Verify the hub public key independently. Set `HUB` to the reachable numeric IPv4 address and port (e.g. `192.0.2.1:51800`), `HUB_PUB` to the verified public key, `SLOT` to 0, 1 or 2, and `bin` to the local executable path. In each node's private directory:

```sh
umask 077
"$bin" genkey > node.key
"$bin" pubkey < node.key
"$bin" join 0.0.0.0:0 "$HUB" "$HUB_PUB" 42 "$SLOT" "invite.$SLOT" < node.key
```

`join` sends the node public key in clear and the single-use invitation only inside a pinned encrypted session. A successful join does **not** approve the member. If the reply is lost after commit, check the enrolled key with `road approve` before retrying. In another shell on the coordinator, in the same Road directory, define `bin` and `road` as above, verify the three public keys and run:

```sh
road approve 0 "$A_PUBLIC"
road approve 1 "$B_PUBLIC"
road approve 2 "$C_PUBLIC"
for a in 0 1 2; do
    for b in 0 1 2; do
        if [ "$a" != "$b" ]; then road grant "$a" "$b"; fi
    done
done
road version
```

Distribute that version as `VERSION`. For a standalone foreground client, run the following on each host with `CAP_NET_ADMIN` and access to `/dev/net/tun`. No systemd, shell helpers or iproute2 are needed at runtime. The client assigns the slot address, sets MTU 1280 and brings up the tunnel. Closing it removes the interface and its route.

```sh
sudo "$bin" client "$HUB" "$HUB_PUB" 42 "$VERSION" "$SLOT" < node.key
```

Append peer slots to restrict the local allowlist; otherwise `client` requests all other slots, subject to Road grants. To instead choose a fixed interface and UDP port, use `mesh` and configure the interface manually, listing the other slots explicitly (example for slot 0; use `1 0 2` or `2 0 1` on the others):

```sh
sudo "$bin" mesh sr0 0.0.0.0:51820 "$HUB" "$HUB_PUB" 42 "$VERSION" 0 1 2 < node.key
# In another terminal on slot 0; change the last octet to SLOT + 1 elsewhere.
sudo ip addr add 10.10.0.1/24 dev sr0
sudo ip link set sr0 up
ping 10.10.0.2
```

Apply local firewall rules before bringing the interface up. The peer list is a local allowlist, not authorization. Both nodes need approval and reciprocal grants. `road revoke 0 1` and `road revoke 1 0` withdraw the pair without stopping other routes. The hub reloads `road.db` every second. Nodes request maps every five seconds, drop denied routes and enforce 30-second leases even during a hub outage. Retain the highest trusted `VERSION` across restarts; runtime version tracking is in memory only.

The hub observes the source of authenticated confirmations on the same UDP socket used for peer traffic. It forwards separately encrypted peer messages while both endpoints probe each other. Two authenticated probe round trips select the direct path. Clients use compact checks between full-MTU probes; repeated full-size failures step down to 1080, then 960, and verify the smaller size. Direct paths carry packets up to their discovered MTU; larger packets can use the hub relay. During outbound traffic, direct silence triggers 200 ms checks; two missed replies normally return traffic to the relay in under a second. Idle peers probe every five seconds. When Linux permits route monitoring, link, IPv4 address and route changes trigger immediate hub reconnection and direct probes without discarding the current session. Mesh MTU is 1280 to fit both layers. The hub can see peer identities and traffic metadata and is trusted to authorize keys, but does not receive the inner session keys.

To enable encrypted TCP relay fallback, start the hub with `silphroad hub 0.0.0.0:51800 --tcp-listen 0.0.0.0:443` (or set `SILPHROAD_TCP_LISTEN`), and append `--tcp-hub HUB_IP:443` to the client/mesh command (or set `SILPHROAD_TCP_HUB`). IPv6 literals use brackets, e.g. `[2001:db8::1]:51800` and `[2001:db8::1]:443`. The hub keeps UDP-only behavior when no TCP listener is configured. Clients try primary TCP before switching to a backup hub. On backup TCP they probe both primary transports and switch back only after authentication. Clients retry UDP while on TCP and migrate back after an authenticated UDP reply. TCP frames carry the same end-to-end encrypted hub packets; TCP itself is not TLS. `silphroad status --json` reports `hub_transport` (`udp` or `tcp`), and peer entries include `path_mtu` when known.

## Connect two hosts

On each host, generate a distinct key in a private directory. Exchange **only the public output** over a trusted channel. Keys use WireGuard base64 format.

```sh
umask 077
./build/silphroad genkey > node.key
./build/silphroad pubkey < node.key
```

Replace the example `192.0.2.x` addresses with reachable local and remote addresses. Allow UDP 51820 from the other host. The source IP **and port** must match the configured endpoint. Use a fresh interface name and non-overlapping tunnel addresses. Run one foreground command on each host with `CAP_NET_ADMIN`:

```sh
# Host B: set A_PUBLIC to host A's public key
sudo ./build/silphroad listen sr0 192.0.2.2:51820 192.0.2.1:51820 10.10.0.2 10.10.0.1 "$A_PUBLIC" < node.key
# Host A: set B_PUBLIC to host B's public key
sudo ./build/silphroad dial sr0 192.0.2.1:51820 192.0.2.2:51820 10.10.0.1 10.10.0.2 "$B_PUBLIC" < node.key
```

In another terminal on each host, assign the same addresses as above. The node sets MTU 1328; Linux installs the peer route. Apply host firewall policy before bringing the link up. Address pinning does **not** limit which services the peer can reach.

```sh
# Host B
sudo ip addr add 10.10.0.2 peer 10.10.0.1 dev sr0
sudo ip link set sr0 up
# Host A
sudo ip addr add 10.10.0.1 peer 10.10.0.2 dev sr0
sudo ip link set sr0 up
ping 10.10.0.2
```

Stop with Ctrl-C. Closing the nonpersistent TUN removes the interface and route. Packets are dropped while disconnected, not queued. The dialer retries every five seconds, rotates keys after two minutes and reconnects after 55 seconds without authenticated inbound traffic. Sessions expire after three minutes. Keep the dialer's clock synchronized: the listener rejects non-increasing initiation timestamps. No pre-shared key, cookie challenges or dynamic endpoint learning are supported. For a kernel peer use a `/32` AllowedIPs entry, matching MTU and fixed listen port; when it initiates, set its endpoint and persistent keepalive to 25 seconds.

## Road CLI

Run `road` commands in a private directory per Road; `road.db` is created there and must stay there. Slots `0` through `253` map to `10.10.0.1` through `10.10.0.254`; the higher slot dials. Existing V1 and V2 databases are upgraded to V3 on the next mutation. Back up `road.db` before upgrading; older builds cannot read the new format. Invitations and private keys are secrets: use `umask 077` and exchange only public keys and invitation tokens over trusted channels.

```sh
# On the coordinator, set A_PUBLIC and B_PUBLIC to the verified public keys.
umask 077
bin=$PWD/build/silphroad
mkdir road-7 && cd road-7 || exit 1
road() { "$bin" road "$@"; }
road init 7
road invite 0 | road enroll 0 "$A_PUBLIC" 192.0.2.1:51820
road invite 1 | road enroll 1 "$B_PUBLIC" 192.0.2.2:51820
road approve 0 "$A_PUBLIC"
road approve 1 "$B_PUBLIC"
road grant 0      # slot 0 can see slot 1
road grant 1      # slot 1 can see slot 0
road map 0 300 > map0.bin
road map 1 300 > map1.bin
road version
```

`road status` prints `ROAD_ID VERSION`, then one line per reserved slot: `SLOT` alone for unused invitations or `SLOT APPROVED PUBLIC_KEY ENDPOINT [GRANTED_SLOT ...]` for members. Approval is 0 or 1.

Commands: `road init ID` creates the Road and is rejected if `road.db` exists; `road version` prints the state version; `road invite SLOT` rotates an unused invitation; `road enroll SLOT PUBKEY ENDPOINT < INVITE` consumes the invitation and stores the key and UDP endpoint; `road approve SLOT PUBKEY` approves an enrolled slot only if `PUBKEY` matches the enrolled key; `road grant SLOT [PEER]` and `road revoke SLOT [PEER]` add or remove directed visibility and reject repeated/absent operations. Only slots 0 and 1 default to each other when `PEER` is omitted. `road map SLOT TTL_SECONDS [PEER]` writes a binary map record to stdout and exits nonzero if approval or grant is missing. Each successful mutation advances the version; `map` does not.

Deliver each map and the version printed above to its host over a trusted channel. Set `VERSION` to that value on each host. Keep the highest accepted version across restarts; the node tracks it only in memory. Use these commands **instead of** `dial` and `listen`, then configure the interfaces with the same `ip` commands as above.

```sh
# Host A (listener)
sudo ./build/silphroad managed sr0 192.0.2.1:51820 7 "$VERSION" map0.bin < node.key
# Host B (dialer)
sudo ./build/silphroad managed sr0 192.0.2.2:51820 7 "$VERSION" map1.bin < node.key
```

Slot 0's map contains its peer endpoint (`192.0.2.2:51820` for slot 1) and tunnel addresses 10.10.0.1/10.10.0.2; slot 1's map is the reverse. `managed` validates Road ID, local public key, version floor, expiry (Unix seconds) and a valid non-zero-port peer endpoint before opening the tunnel. It re-reads `MAP` about once per realtime second and exits with `Road map expired, withdrawn or changed` if the map expires, is withdrawn, is unreadable, or changes the pinned peer endpoint or tunnel addresses. A renewed map cannot retarget a live session, decrease the version or shorten a lease at the same version. A backwards step in observed Unix seconds also stops the node. Replace a map file atomically if you renew it while the node runs; do not modify `road.db` while it is in use.

### Trusted files and expiry

`road.db` and maps are local same-build snapshots with a kind field and CRC32 checksum. CRC detects accidental corruption, not forgery: anyone who can write the directory can alter state, so protect the directory with file permissions, a private account and trusted control access. The Road directory is `flock`ed during updates and `road.db` is replaced atomically from `.road.db.new`; a crash can leave `.road.db.new`, which the next save discards.

- Expiry: maps carry a Unix-second `expires` value. A map with `now >= expires` is rejected at startup and terminates a running `managed` node. Set `TTL_SECONDS` to a positive value; clock errors also fail.
- Revocation: `road revoke SLOT` removes that slot's grant, so new maps for that slot fail. A node already running keeps its old map until expiry; remove its local map to stop it on the next check. To withdraw both maps, revoke both grants and remove both copies.
- Road isolation: maps are bound to `ROAD_ID`, local key and peer key. A map from another Road, a stale version below the supplied `MIN_VERSION`, or a mismatched key/endpoint is rejected.

## STUN discovery

`discover BIND SERVER` sends a STUN Binding request (3 second timeout, 500 ms retry) and prints the mapped endpoint to stdout as `ip:port` (IPv6 as `[ip]:port`). Both arguments are numeric endpoints; the bind port may be `0` for an ephemeral port, the server port must be nonzero, and both must use the same address family. It accepts XOR-MAPPED-ADDRESS or MAPPED-ADDRESS and ignores replies from other origins or with mismatched transaction IDs until the timeout. Mapped results are not yet consumed by `managed` or `dial`/`listen`; endpoints are still configured explicitly.

```sh
./build/silphroad discover 127.0.0.1:0 127.0.0.1:3478  # prints 127.0.0.1:<port>
./build/silphroad discover '[::1]:0' '[::1]:3478'     # prints [::1]:<port>
```

Exit codes on failure are distinct nonzero values: `1` invalid arguments, `2` bind/poller, `3` send, `4` receive/poll, `5` timeout or no valid matching response, `6` invalid/error STUN response, `7` randomness, `8` output write.

## Limitations

- Low-level `mesh` requires an explicit peer list, a reachable IPv4 UDP hub and synchronized clocks. Use the interactive client for automatic peer discovery, private DNS and local service policies. There is no TCP fallback or Tailscale control-plane compatibility.
- `road.db` is not encrypted and relies on directory permissions. Local `managed` maps remain unsigned trusted files; `mesh` authenticates the hub instead.
- `managed` creates a TUN interface with `CAP_NET_ADMIN`; it sets MTU 1328 and does not configure addresses/routes.
- Manual `dial`/`listen` cannot be combined with `managed`; choose one mode.
- Tunnel traffic is IPv4 only, and addresses are pinned to the local/peer tunnel addresses in the map.
- The node runs on Linux x86-64 and ARM64. The dashboard and its bundled download are x86-64 only. Windows 11 runtime coverage is limited to the [Link suites](tests/windows/README.md), not Wintun or the daemon.

## Boundaries

[Tailcat](https://tailscale.com/blog/tailcat) is a standalone use of the Tailscale data plane, not the protocol that manages a tailnet. It bootstraps two peers from an address and rendezvous exchange rather than a coordination server. Build one transport with two sources of peer information, not a mesh of Tailcat sessions.

- **Road** (`src/road/`): enrollment, approval, address allocation, grants and per-node network maps. `membership.hydro` currently checks one explicit visibility grant against two approved, distinct members of the same Road. Zero IDs are unassigned. Membership records and grants must come from trusted control state, never peer assertions.
- **Link** (`src/link/`): encrypted packets, discovery and direct/relay path selection. `derp.hydro` currently reads a [DERP header](https://github.com/tailscale/tailscale/blob/main/derp/derp.go) without allocating or consuming a partial header. A complete header does not imply a valid body. Enforce frame-specific limits before buffering.
- **Node** (`src/node/`): owns the private key, UDP socket, TUN and address checks. `src/link/peer.hydro` manages one pinned peer, including handshake replay checks and responder key confirmation. `src/link/transport.hydro` authenticates packets and tracks a 1,024-counter replay window. `managed` loads and revalidates a local Road map; service grants are not implemented.

Keep Road's API independent of Tailscale's hosted control protocol. Target interoperability separately for each Link feature using pinned fixtures and real peers. A [Tailcat address](https://github.com/tailscale/tailcat/blob/4b79d11c8ee9ea1010007a5b50a8dd6ad04f20b2/wire.go) can contain a preshared key: treat invitations as secrets, not printable node identifiers.

## Delivery plan

1. **Two local peers (available).** Static configuration, direct UDP, [WireGuard](https://www.wireguard.com/protocol/) packet exchange, replay rejection, rekey and Linux TUN.
2. **Managed Roads (available).** Local administration, authenticated remote enrollment and per-pair map distribution.
3. **Reachability (UDP available).** Hub-assisted discovery, direct upgrade and encrypted relay fallback. TCP/TLS relay support for networks that block all UDP remains future work.
4. **Standalone streams.** Add Tailcat address parsing, rendezvous and userspace IPv6/TCP. Check listen and dial in both directions against a pinned Tailcat release without a coordinator, TUN or root. Userspace TCP is a substantial separate dependency; packet parsing alone does not supply it.

## Sapphire upstream split

Sapphire supplies `std/crypto/noise_ikpsk2.asm` (WireGuard IKpsk2/BLAKE2s), ChaCha20-Poly1305, X25519, randomness, UDP, polling and TUN. Its overlay branch also includes CBOR, STUN and userspace IPv6/TCP for later milestones. WireGuard session policy, DERP, discovery, invitation schemas, enrollment and map semantics belong here.
