# Silphroad

A self-hosted private mesh in Sapphire and Hydro. A **Road** is one private network. **Link** is the peer transport, usable without a Road or an account.

**Status: experimental Linux x86-64 two-node tunnel with a local Road CLI.** Two nodes can carry IPv4 traffic between fixed addresses with WireGuard handshakes and encrypted UDP. A trusted Road directory can enroll, approve, grant, revoke and issue expiring maps for exactly two members, and a node can run from a map with `managed`. Tested against the Linux WireGuard driver in both roles. No relay, roaming, DNS or Tailscale control-plane compatibility yet. Not audited for production use.

## Build

Use [Sapphire's std/silphroad branch](https://github.com/sharkkhq/sapphire/tree/std/silphroad) at `7c127f0e`. In that checkout run `make` then `make hydro`. Here, set `export SAPPHIRE_ROOT=/path/to/checkout` (default `~/Sharkk/sapphire-wt/silphroad`).

```sh
make road    # Road policy, maps and local storage
make link    # DERP, transport and peer modules
make node    # build/silphroad
make test    # offline suite, no privileges needed
make integration                            # two static SilphRoad nodes
MANAGED=1 make integration                  # renewal, expiry, rollback and withdrawal
KERNEL_PEER=1 make integration              # Linux WireGuard responder
KERNEL_PEER=1 KERNEL_DIAL=1 make integration # Linux WireGuard initiator
```

Integration uses isolated user, mount and network namespaces, `/dev/net/tun`, `ip` and `ping`. Kernel peer runs also need `wg` and kernel WireGuard support. The executable needs no Go or C runtime.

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

In another terminal on each host, assign the same addresses as above. The node sets MTU 1248; Linux installs the peer route. Apply host firewall policy before bringing the link up. Address pinning does **not** limit which services the peer can reach.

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

Run `road` commands in a private directory per Road; `road.db` is created there and must stay there. Slot `0` listens, slot `1` dials. Invitations and private keys are secrets: use `umask 077` and exchange only public keys and invitation tokens over trusted channels.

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

Commands: `road init ID` creates the Road and is rejected if `road.db` exists; `road version` prints the state version; `road invite SLOT` rotates an unused invitation; `road enroll SLOT PUBKEY ENDPOINT < INVITE` consumes the invitation and stores the key and UDP endpoint; `road approve SLOT PUBKEY` approves an enrolled slot only if `PUBKEY` matches the enrolled key; `road grant SLOT` and `road revoke SLOT` add or remove directed visibility for the peer slot (`1 - SLOT`), and both reject repeated/absent operations; `road map SLOT TTL_SECONDS` writes a binary map record to stdout and exits nonzero if approval or grant is missing. Each successful mutation advances the version; `map` does not.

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

- Two members only (slot 0 listen, slot 1 dial); no relay, STUN-driven roaming, NAT traversal, DNS, multi-peer Roads or service-level grants yet.
- Road state is a trusted local file, not an authenticated coordinator. `road.db` is not encrypted and is protected only by directory permissions; maps are unsigned local records accepted because `managed` trusts the path passed to it.
- `managed` creates a TUN interface with `CAP_NET_ADMIN`; it sets MTU 1248 and does not configure addresses/routes.
- Manual `dial`/`listen` cannot be combined with `managed`; choose one mode.
- Tunnel traffic is IPv4 only, and addresses are pinned to the local/peer tunnel addresses in the map.
- One platform: Linux x86-64. Not audited for production use.

## Boundaries

[Tailcat](https://tailscale.com/blog/tailcat) is a standalone use of the Tailscale data plane, not the protocol that manages a tailnet. It bootstraps two peers from an address and rendezvous exchange rather than a coordination server. Build one transport with two sources of peer information, not a mesh of Tailcat sessions.

- **Road** (`src/road/`): enrollment, approval, address allocation, grants and per-node network maps. `membership.hydro` currently checks one explicit visibility grant against two approved, distinct members of the same Road. Zero IDs are unassigned. Membership records and grants must come from trusted control state, never peer assertions.
- **Link** (`src/link/`): encrypted packets, discovery and direct/relay path selection. `derp.hydro` currently reads a [DERP header](https://github.com/tailscale/tailscale/blob/main/derp/derp.go) without allocating or consuming a partial header. A complete header does not imply a valid body. Enforce frame-specific limits before buffering.
- **Node** (`src/node/`): owns the private key, UDP socket, TUN and address checks. `src/link/peer.hydro` manages one pinned peer, including handshake replay checks and responder key confirmation. `src/link/transport.hydro` authenticates packets and tracks a 1,024-counter replay window. `managed` loads and revalidates a local Road map; service grants are not implemented.

Keep Road's API independent of Tailscale's hosted control protocol. Target interoperability separately for each Link feature using pinned fixtures and real peers. A [Tailcat address](https://github.com/tailscale/tailcat/blob/4b79d11c8ee9ea1010007a5b50a8dd6ad04f20b2/wire.go) can contain a preshared key: treat invitations as secrets, not printable node identifiers.

## Delivery plan

1. **Two local peers (available).** Static configuration, direct UDP, [WireGuard](https://www.wireguard.com/protocol/) packet exchange, replay rejection, rekey and Linux TUN.
2. **One managed Road (local CLI available).** Replace trusted file delivery with authenticated remote enrollment and map distribution. Keep platform-specific interface handling out of Link.
3. **Reachability.** Exercise a self-hosted DERP relay with UDP blocked. Add STUN and authenticated discovery, then prove direct upgrade and fallback without losing peer identity. Do not depend on public relay infrastructure.
4. **Standalone streams.** Add Tailcat address parsing, rendezvous and userspace IPv6/TCP. Check listen and dial in both directions against a pinned Tailcat release without a coordinator, TUN or root. Userspace TCP is a substantial separate dependency; packet parsing alone does not supply it.

## Sapphire upstream split

Sapphire supplies `std/crypto/noise_ikpsk2.asm` (WireGuard IKpsk2/BLAKE2s), ChaCha20-Poly1305, X25519, randomness, UDP, polling and TUN. Its overlay branch also includes CBOR, STUN and userspace IPv6/TCP for later milestones. WireGuard session policy, DERP, discovery, invitation schemas, enrollment and map semantics belong here.
