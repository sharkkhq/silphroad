import "std/host_exe.asm" as host
import "road.asm" as road
import "map.asm" as maps
import "state.asm" as state
import "map_tests.asm" as map_tests
import "state_tests.asm" as state_tests
import "std/net/udp.hydro" as udp
import "std/os/net.asm" as net
import "std/os/poll.asm" as poll
import "std/os/vm.asm" as vm
import "link.asm" as link
import "std/crypto/chacha20_poly1305.hydro" as cc
import "std/mem.hydro" as mem
import "std/str.hydro" as strings
import "std/os/fs.asm" as osfs
import "std/enc/codec.hydro" as codec
import "std/fmt.hydro" as fmt
import "std/net/dns.hydro" as net_dns
import "std/os/time.asm" as clock
import "std/crypto/random.asm" as random
import "std/crypto/blake2s.hydro" as blake2s
import "std/crypto/fe25519.hydro" as fe
import "std/crypto/x25519.hydro" as x25519
import "std/crypto/noise_ikpsk2.hydro" as noise
import "transport.asm" as transport
import "peer.asm" as peer
import "peer_tests.asm" as sessions
import "transport_tests.asm" as checks
import "directory.asm" as directory
import "dns.asm" as road_dns
import "directory_tests.asm" as dir_tests
import "dns_tests.asm" as dns_tests
import "services.asm" as services
import "services_tests.asm" as services_tests
import "std/crypto/sha256.hydro" as sha256
import "std/crypto/sha512.hydro" as sha512
import "std/crypto/ed25519.hydro" as ed25519
import "manifest.asm" as manifest
import "manifest_tests.asm" as manifest_tests
import "std/os/linux.asm" as linux
import "std/os/linux_proc.asm" as proc
import "std/os/tun.asm" as tun
import "lifecycle.asm" as lifecycle
import "cli.asm" as cli
import "ping.asm" as ping
import "version.asm" as ver
import "interface.asm" as iface
import "rtnetlink.asm" as rtnetlink
import "std/parse.hydro" as parse
import "std/json.hydro" as json
import "admin.asm" as admin
import "mesh.asm" as mesh
import "relay_tcp.asm" as relay_tcp
import "store.asm" as store
import "join.asm" as join
import "hub.asm" as hub
import "mesh_tests.asm" as mesh_tests
import "tests.asm" as suite
import "std/net/ip.hydro" as ip
import "ipv6.asm" as ipv6
import "ipv6_tests.asm" as ipv6_tests
import "ipc.asm" as ipc
import "ipc_tests.asm" as ipc_tests

org host.ORG_BASE
emit host.header_wx(entry=host._start, text_end=text_end, mem_end=mem_end)
emit host.start_main(entry_fn=ipc_tests.main)
emit ip.text
emit ipv6.text
emit ipv6_tests.text
emit ipc.text
emit ipc_tests.text
emit road.text
emit maps.text
emit state.text
emit map_tests.text
emit state_tests.text
emit udp.text
emit net.text
emit poll.text
emit vm.text
emit link.text
emit mem.text
emit strings.text
emit osfs.text
emit codec.text
emit fmt.text
emit net_dns.text
emit clock.text
emit random.text
emit blake2s.text
emit fe.text
emit x25519.text
emit cc.text
emit noise.text
emit peer.text
emit sessions.text
emit transport.text
emit checks.text
emit directory.text
emit road_dns.text
emit dir_tests.text
emit dns_tests.text
emit services.text
emit services_tests.text
emit sha256.text
emit sha512.text
emit ed25519.text
emit manifest.text
emit manifest_tests.text
emit linux.text
emit proc.text
emit tun.text
emit lifecycle.text
emit cli.text
emit ping.text
emit ver.text
emit iface.text
emit rtnetlink.text
emit relay_tcp.text
emit store.text
emit join.text
emit hub.text
emit parse.text
emit json.text
emit json.text_writer
emit admin.text
emit mesh.text
emit mesh_tests.text
emit suite.text
align 16
emit ip.rodata
emit ipv6_tests.rodata
emit ipc.rodata
emit ipc_tests.rodata
emit state_tests.rodata
emit codec.rodata
emit checks.rodata
emit directory.rodata
emit road_dns.rodata
emit dir_tests.rodata
emit dns_tests.rodata
emit services.rodata
emit services_tests.rodata
emit sha512.rodata
emit ed25519.rodata
emit manifest.rodata
emit manifest_tests.rodata
emit cli.rodata
emit ping.rodata
emit iface.rodata
emit store.rodata
emit join.rodata
emit hub.rodata
emit admin.rodata
emit mesh.rodata
emit mesh_tests.rodata
align host.PAGE_SIZE
text_end:
emit host.footer
mem_end:
