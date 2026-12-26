import "std/host_exe.asm" as host
import "std/mem.asm" as mem
import "std/str.asm" as strings
import "std/os/fs.asm" as osfs
import "std/os/linux.asm" as linux
import "std/os/linux_proc.asm" as proc
import "lifecycle.asm" as lifecycle
import "control.asm" as control
import "std/os/time.asm" as clock
import "std/os/net.asm" as net
import "std/os/poll.asm" as poll
import "std/os/tun.asm" as tun
import "std/net/udp.asm" as udp
import "std/net/dns.asm" as net_dns
import "std/enc/codec.asm" as codec
import "std/crypto/random.asm" as random
import "std/crypto/blake2s.asm" as blake2s
import "std/crypto/fe25519.asm" as fe
import "std/crypto/x25519.asm" as x25519
import "std/crypto/chacha20_poly1305.asm" as cc
import "std/crypto/noise_ikpsk2.asm" as noise
import "transport.asm" as transport
import "peer.asm" as peer
import "std/fmt.asm" as fmt
import "road.asm" as membership
import "state.asm" as state
import "map.asm" as maps
import "store.asm" as store
import "cli.asm" as cli
import "std/parse.asm" as parse
import "std/json.asm" as json
import "admin.asm" as admin
import "ping.asm" as ping
import "join.asm" as join
import "directory.asm" as directory
import "dns.asm" as road_dns
import "ssh.asm" as ssh
import "hub.asm" as hub
import "relay_tcp.asm" as relay_tcp
import "services.asm" as services
import "mesh.asm" as mesh
import "rtnetlink.asm" as rtnetlink
import "interface.asm" as iface
import "std/crypto/sha256.asm" as sha256
import "std/crypto/sha512.asm" as sha512
import "std/crypto/ed25519.asm" as ed25519
import "manifest.asm" as manifest
import "standalone.asm" as standalone
import "node.asm" as node
import "std/net/stun.asm" as stun
import "std/hash/crc32.asm" as crc32
import "discover.asm" as discovery
import "version.asm" as ver

org host.ORG_BASE
emit host.header_wx(entry=host._start, text_end=text_end, mem_end=mem_end)
emit host.start_main(entry_fn=node.main)
emit mem.text
emit strings.text
emit osfs.text
emit linux.text
emit proc.text
emit lifecycle.text
emit control.text
emit control.rodata
emit clock.text
emit net.text
emit poll.text
emit tun.text
emit udp.text
emit net_dns.text
emit codec.text
emit codec.rodata
emit random.text
emit blake2s.text
emit fe.text
emit x25519.text
emit cc.text
emit noise.text
emit transport.text
emit peer.text
emit fmt.text
emit membership.text
emit state.text
emit maps.text
emit store.text
emit store.rodata
emit cli.text
emit cli.rodata
emit parse.text
emit json.text
emit json.text_writer
emit ping.text
emit ping.rodata
emit admin.text
emit admin.rodata
emit join.text
emit join.rodata
emit directory.text
emit directory.rodata
emit road_dns.text
emit road_dns.rodata
emit ssh.text
emit ssh.rodata
emit relay_tcp.text
emit hub.text
emit hub.rodata
emit services.text
emit services.rodata
emit mesh.text
emit mesh.rodata
emit rtnetlink.text
emit iface.text
emit iface.rodata
emit sha256.text
emit sha512.text
emit sha512.rodata
emit ed25519.text
emit ed25519.rodata
emit manifest.text
emit manifest.rodata
emit standalone.text
emit standalone.rodata
emit node.text
emit node.rodata
emit stun.text
emit crc32.text
emit crc32.rodata
emit discovery.text
emit discovery.rodata
emit ver.text
align host.PAGE_SIZE
text_end:
emit host.footer
mem_end:
