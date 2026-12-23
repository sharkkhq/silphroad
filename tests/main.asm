import "std/host_exe.asm" as host
import "road.asm" as road
import "link.asm" as link
import "tests.asm" as suite

org host.ORG_BASE
emit host.header_wx(entry=host._start, text_end=text_end, mem_end=mem_end)
emit host.start_main(entry_fn=suite.main)
emit road.text
emit link.text
emit suite.text
align host.PAGE_SIZE
text_end:
emit host.footer
mem_end:
