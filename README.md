# Silphroad

A self-hosted private mesh in Sapphire and Hydro. A **Road** is one private network. **Link** is the peer transport, usable without a Road or an account.

**Status:** offline library scaffold. No server, tunnel, encryption or Tailscale interoperability yet. Do not use it to protect traffic.

## Build

Use a built [Sapphire](https://github.com/sharkkhq/sapphire) checkout (tested with `0b121a2b`, Sapphire 0.28.0-dev and Hydro 0.3.0-dev). Make defaults to `~/Sharkk/sapphire`; override with `SAPPHIRE_ROOT=/path/to/sapphire`.

```sh
make road    # build/road.asm
make link    # build/link.asm
make test    # assemble and run the offline Linux x86-64 suite
```

The two portable Hydro modules compile independently. `tests/main.asm` links both with Sapphire's host entry point. No Go, C runtime, privileged device or external network is required.

## Boundaries

[Tailcat](https://tailscale.com/blog/tailcat) is a standalone use of the Tailscale data plane, not the protocol that manages a tailnet. It bootstraps two peers from an address and rendezvous exchange rather than a coordination server. Build one transport with two sources of peer information, not a mesh of Tailcat sessions.

- **Road** (`src/road/`): enrollment, approval, address allocation, grants and per-node network maps. `membership.hydro` currently checks one explicit visibility grant against two approved, distinct members of the same Road. Zero IDs are unassigned. Membership records and grants must come from trusted control state, never peer assertions.
- **Link** (`src/link/`): encrypted packets, discovery and direct/relay path selection. `derp.hydro` currently reads a [DERP header](https://github.com/tailscale/tailscale/blob/main/derp/derp.go) without allocating or consuming a partial header. A complete header does not imply a valid body. Enforce frame-specific limits before buffering.
- **Node** (planned): combines Link with either a Road map or a standalone invitation. It owns private keys, validates map revision and expiry, removes revoked peers and enforces service policy locally. Visibility alone never authorizes traffic. The coordinator neither receives node private keys nor forwards payloads.

Keep Road's API independent of Tailscale's hosted control protocol. Target interoperability separately for each Link feature using pinned fixtures and real peers. A [Tailcat address](https://github.com/tailscale/tailcat/blob/4b79d11c8ee9ea1010007a5b50a8dd6ad04f20b2/wire.go) can contain a preshared key: treat invitations as secrets, not printable node identifiers.

## Delivery plan

1. **Two local peers.** Start with static public peer configuration and loopback UDP. Implement the [WireGuard protocol](https://www.wireguard.com/protocol/) against published vectors and an independent reference peer. Require authenticated packet exchange, replay rejection, rekey and loss recovery before adding discovery. This proves the shared transport without a relay, coordinator or TCP stack.
2. **One managed Road.** Build a single self-hosted coordinator with durable state and authenticated enrollment. Create a Road, redeem a single-use invitation, approve two nodes and distribute versioned, expiring maps. Demonstrate grant, revocation, restart and cross-Road isolation. Add Linux TUN for ordinary applications; keep it out of Link.
3. **Reachability.** Exercise a self-hosted DERP relay with UDP blocked. Add STUN and authenticated discovery, then prove direct upgrade and fallback without losing peer identity. Do not depend on public relay infrastructure.
4. **Standalone streams.** Add Tailcat address parsing, rendezvous and userspace IPv6/TCP. Check listen and dial in both directions against a pinned Tailcat release without a coordinator, TUN or root. Userspace TCP is a substantial separate dependency; packet parsing alone does not supply it.

## Sapphire upstream split

Reuse `std/os/{net,poll,time}.asm`, `std/net/{udp,wire}.asm`, `std/enc/codec.asm` and `std/crypto/{random,x25519,blake2s,chacha20_poly1305}.asm`. Verify exact variants before integrating: `std/crypto/noise.asm` provides XX/IK with SHA-256, not WireGuard's IKpsk2 with BLAKE2s. Do not substitute one for the other.

Propose reusable additions in Sapphire when the first consumer needs them: tested Noise suite support, bounded CBOR reading/writing, STUN codecs, dual-stack UDP and a TUN facade. Check existing coverage first. Use caller-owned storage, explicit errors, portable Hydro bindings and independent vectors. Keep WireGuard session policy, DERP, discovery, invitation schemas, enrollment and map semantics here. Neither current module needs a standard-library fork.
