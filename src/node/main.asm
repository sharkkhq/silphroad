import "std/host_exe.asm" as host
import "std/mem.asm" as mem
import "std/str.asm" as strings
import "std/os/fs.asm" as osfs
import "std/os/time.asm" as clock
import "std/os/net.asm" as net
import "std/os/poll.asm" as poll
import "std/os/tun.asm" as tun
import "std/net/udp.asm" as udp
import "std/enc/codec.asm" as codec
import "std/crypto/random.asm" as random
import "std/crypto/blake2s.asm" as blake2s
import "std/crypto/fe25519.asm" as fe
import "std/crypto/x25519.asm" as x25519
import "std/crypto/chacha20_poly1305.asm" as cc
import "std/crypto/noise_ikpsk2.asm" as noise
import "transport.asm" as transport
import "peer.asm" as peer
import "node.asm" as node
import "std/net/stun.asm" as stun
import "std/hash/crc32.asm" as crc32
import "discover.asm" as discovery

org host.ORG_BASE
emit host.header_wx(entry=host._start, text_end=text_end, mem_end=mem_end)
emit host.start_main(entry_fn=node.main)
emit mem.text
emit strings.text
emit osfs.text
emit clock.text
emit net.text
emit poll.text
emit tun.text
emit udp.text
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
emit node.text
emit node.rodata
emit stun.text
emit crc32.text
emit crc32.rodata
emit discovery.text
emit discovery.rodata
align host.PAGE_SIZE
text_end:
emit host.footer
mem_end:
