import "std/host_exe.asm" as host
import "std/mem.hydro" as mem
import "std/str.hydro" as strings
import "std/os/fs.asm" as osfs
import "std/os/linux.asm" as linux
import "std/os/linux_proc.asm" as proc
import "lifecycle.asm" as lifecycle
import "control.asm" as control
import "std/os/time.asm" as clock
import "std/os/net.asm" as net
import "std/os/poll.asm" as poll
import "std/os/vm.asm" as vm
import "std/os/tun.asm" as tun
import "std/net/udp.hydro" as udp
import "std/net/ip.hydro" as ip
import "std/net/dns.hydro" as net_dns
import "std/enc/codec.hydro" as codec
import "std/crypto/random.asm" as random
import "std/crypto/blake2s.hydro" as blake2s
import "std/crypto/fe25519.hydro" as fe
import "std/crypto/x25519.hydro" as x25519
import "std/crypto/chacha20_poly1305.hydro" as cc
import "std/crypto/noise_ikpsk2.hydro" as noise
import "transport.asm" as transport
import "peer.asm" as peer
import "std/fmt.hydro" as fmt
import "road.asm" as membership
import "state.asm" as state
import "map.asm" as maps
import "store.asm" as store
import "cli.asm" as cli
import "std/parse.hydro" as parse
import "std/json.hydro" as json
import "ipc.asm" as ipc
import "admin.asm" as admin
import "ping.asm" as ping
import "join.asm" as join
import "directory.asm" as directory
import "ipv6.asm" as ipv6
import "dns.asm" as road_dns
import "ssh.asm" as ssh
import "hub.asm" as hub
import "relay_tcp.asm" as relay_tcp
import "services.asm" as services
import "mesh.asm" as mesh
import "rtnetlink.asm" as rtnetlink
import "interface.asm" as iface
import "std/crypto/sha256.hydro" as sha256
import "std/crypto/sha512.hydro" as sha512
import "std/crypto/ed25519.hydro" as ed25519
import "manifest.asm" as manifest
import "standalone.asm" as standalone
import "node.asm" as node
import "std/net/stun.hydro" as stun
import "std/hash/crc32.hydro" as crc32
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
emit clock.text
emit net.text
emit poll.text
emit vm.text
emit tun.text
emit udp.text
emit ip.text
emit net_dns.text
emit codec.text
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
emit cli.text
emit parse.text
emit json.text
emit json.text_writer
emit ping.text
emit ipc.text
emit admin.text
emit join.text
emit directory.text
emit ipv6.text
emit road_dns.text
emit ssh.text
emit relay_tcp.text
emit hub.text
emit services.text
emit mesh.text
emit rtnetlink.text
emit iface.text
emit sha256.text
emit sha512.text
emit ed25519.text
emit manifest.text
emit standalone.text
emit node.text
emit stun.text
emit crc32.text
emit discovery.text
emit ver.text
align 16
emit ip.rodata
emit control.rodata
emit codec.rodata
emit store.rodata
emit cli.rodata
emit ping.rodata
emit ipc.rodata
emit admin.rodata
emit join.rodata
emit directory.rodata
emit road_dns.rodata
emit ssh.rodata
emit hub.rodata
emit services.rodata
emit mesh.rodata
emit iface.rodata
emit sha512.rodata
emit ed25519.rodata
emit manifest.rodata
emit standalone.rodata
emit node.rodata
emit crc32.rodata
emit discovery.rodata
align host.PAGE_SIZE
text_end:
emit host.footer
mem_end:
// Keep std/os/linux_proc.asm's align 4 between _sc_dev_null and find_on_path
// live when spawn_capture and find_on_path are used without spawn_io on aarch64.
if_arch aarch64
	assert (proc.spawn_io & 3) == 0
	assert (proc.find_on_path & 3) == 0
end
