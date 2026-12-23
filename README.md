# Silphroad

A self-hosted private mesh in Sapphire and Hydro. A **Road** is one private network. **Link** is the peer transport, usable without a Road or an account.

**Status: experimental Linux x86-64 point-to-point tunnel.** Two nodes can carry IPv4 traffic between fixed addresses with WireGuard handshakes and encrypted UDP. Tested against the Linux WireGuard driver in both roles. No managed enrollment, relay, roaming or Tailscale control-plane compatibility yet. Not audited for production use.

## Build

Use [Sapphire's std/silphroad branch](https://github.com/sharkkhq/sapphire/tree/std/silphroad) at `7c127f0e`. In that checkout run `make` then `make hydro`. Here, set `export SAPPHIRE_ROOT=/path/to/checkout` (default `~/Sharkk/sapphire-wt/silphroad`).

```sh
make road    # build/road.asm
make link    # DERP, transport and peer modules
make node    # build/silphroad
make test    # offline suite, no privileges needed
make integration                            # two SilphRoad nodes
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

## Boundaries

[Tailcat](https://tailscale.com/blog/tailcat) is a standalone use of the Tailscale data plane, not the protocol that manages a tailnet. It bootstraps two peers from an address and rendezvous exchange rather than a coordination server. Build one transport with two sources of peer information, not a mesh of Tailcat sessions.

- **Road** (`src/road/`): enrollment, approval, address allocation, grants and per-node network maps. `membership.hydro` currently checks one explicit visibility grant against two approved, distinct members of the same Road. Zero IDs are unassigned. Membership records and grants must come from trusted control state, never peer assertions.
- **Link** (`src/link/`): encrypted packets, discovery and direct/relay path selection. `derp.hydro` currently reads a [DERP header](https://github.com/tailscale/tailscale/blob/main/derp/derp.go) without allocating or consuming a partial header. A complete header does not imply a valid body. Enforce frame-specific limits before buffering.
- **Node** (`src/node/`): owns the private key, UDP socket, TUN and address checks. `src/link/peer.hydro` manages one pinned peer, including handshake replay checks and responder key confirmation. `src/link/transport.hydro` authenticates packets and tracks a 1,024-counter replay window. Road maps and service grants are not yet connected.

Keep Road's API independent of Tailscale's hosted control protocol. Target interoperability separately for each Link feature using pinned fixtures and real peers. A [Tailcat address](https://github.com/tailscale/tailcat/blob/4b79d11c8ee9ea1010007a5b50a8dd6ad04f20b2/wire.go) can contain a preshared key: treat invitations as secrets, not printable node identifiers.

## Delivery plan

1. **Two local peers (available).** Static configuration, direct UDP, [WireGuard](https://www.wireguard.com/protocol/) packet exchange, replay rejection, rekey and Linux TUN.
2. **One managed Road.** Build a single self-hosted coordinator with durable state and authenticated enrollment. Create a Road, redeem a single-use invitation, approve two nodes and distribute versioned, expiring maps. Demonstrate grant, revocation, restart and cross-Road isolation. Keep platform-specific interface handling out of Link.
3. **Reachability.** Exercise a self-hosted DERP relay with UDP blocked. Add STUN and authenticated discovery, then prove direct upgrade and fallback without losing peer identity. Do not depend on public relay infrastructure.
4. **Standalone streams.** Add Tailcat address parsing, rendezvous and userspace IPv6/TCP. Check listen and dial in both directions against a pinned Tailcat release without a coordinator, TUN or root. Userspace TCP is a substantial separate dependency; packet parsing alone does not supply it.

## Sapphire upstream split

Sapphire supplies `std/crypto/noise_ikpsk2.asm` (WireGuard IKpsk2/BLAKE2s), ChaCha20-Poly1305, X25519, randomness, UDP, polling and TUN. Its overlay branch also includes CBOR, STUN and userspace IPv6/TCP for later milestones. WireGuard session policy, DERP, discovery, invitation schemas, enrollment and map semantics belong here.
