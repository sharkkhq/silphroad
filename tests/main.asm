import "std/host_exe.asm" as host
import "road.asm" as road
import "map.asm" as maps
import "state.asm" as state
import "map_tests.asm" as map_tests
import "state_tests.asm" as state_tests
import "std/net/udp.asm" as udp
import "std/os/net.asm" as net
import "std/os/poll.asm" as poll
import "link.asm" as link
import "std/crypto/chacha20_poly1305.asm" as cc
import "std/mem.asm" as mem
import "std/os/time.asm" as clock
import "std/crypto/random.asm" as random
import "std/crypto/blake2s.asm" as blake2s
import "std/crypto/fe25519.asm" as fe
import "std/crypto/x25519.asm" as x25519
import "std/crypto/noise_ikpsk2.asm" as noise
import "transport.asm" as transport
import "peer.asm" as peer
import "peer_tests.asm" as sessions
import "transport_tests.asm" as checks
import "tests.asm" as suite

org host.ORG_BASE
emit host.header_wx(entry=host._start, text_end=text_end, mem_end=mem_end)
emit host.start_main(entry_fn=suite.main)
emit road.text
emit maps.text
emit state.text
emit map_tests.text
emit state_tests.text
emit state_tests.rodata
emit udp.text
emit net.text
emit poll.text
emit link.text
emit mem.text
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
emit checks.rodata
emit suite.text
align host.PAGE_SIZE
text_end:
emit host.footer
mem_end:
