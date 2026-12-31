import "std/host_exe.asm" as host
import "std/mem.hydro" as mem
import "std/str.hydro" as strings
import "std/fmt.hydro" as fmt
import "std/parse.hydro" as parse
import "std/json.hydro" as json
import "std/os/fs.asm" as osfs
import "std/os/linux.asm" as linux
import "std/os/time.asm" as clock
import "std/os/net.asm" as net
import "std/os/poll.asm" as poll
import "std/os/vm.asm" as vm
import "std/net/udp.hydro" as udp
import "std/net/http.hydro" as http
import "std/net/http_chunked.hydro" as chunks
import "std/enc/codec.hydro" as codec
import "std/crypto/random.asm" as random
import "std/crypto/sha256.hydro" as sha
import "std/hash/crc32.hydro" as crc
import "road.asm" as membership
import "state.asm" as state
import "map.asm" as maps
import "store.asm" as store
import "cli.asm" as cli
import "directory.asm" as directory
import "version.asm" as ver
import "assets.asm" as assets
import "auth.asm" as auth
import "request.asm" as request
import "api.asm" as api
import "dashboard.asm" as dashboard

org host.ORG_BASE
emit host.header_wx(entry=host._start, text_end=text_end, mem_end=mem_end)
emit host.start_main(entry_fn=dashboard.main)
emit mem.text
emit strings.text
emit fmt.text
emit parse.text
emit json.text
emit json.text_writer
emit osfs.text
emit linux.text
emit clock.text
emit net.text
emit poll.text
emit vm.text
emit udp.text
emit http.text
emit chunks.text
emit codec.text
emit random.text
emit sha.text
emit crc.text
emit membership.text
emit state.text
emit maps.text
emit store.text
emit cli.text
emit directory.text
emit ver.text
emit auth.text
emit request.text
emit api.text
emit dashboard.text
emit assets.text
align 16
emit codec.rodata
emit crc.rodata
emit store.rodata
emit cli.rodata
emit directory.rodata
emit auth.rodata
emit request.rodata
emit api.rodata
emit dashboard.rodata
align host.PAGE_SIZE
text_end:
emit host.footer
mem_end:
