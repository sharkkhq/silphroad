// tests/windows/peer_transport.asm — Windows x64 PE32+ host for Silphroad's pure
// link/transport tests (tests/transport.hydro) and link/peer tests (tests/peer.hydro).
//
// Built by tests/windows/check.sh with the hydro output for win64_x64 in the include
// directory. Exits 0 and prints SILPHROAD_WIN64_PEER_TRANSPORT_OK when both suites pass.
// On failure prints the failing suite and its positive step code and exits with that code.
//
// The only Windows imports are those required by the emitted modules:
//   KERNEL32.dll (ExitProcess, console I/O, QPC/QPF, GetSystemTimePreciseAsFileTime, ...)
//   bcrypt.dll   (BCryptGenRandom, used by peer.exchange)

org 0
import "std/abi/pe64.asm" as pe
import "std/pe64_exe.asm" as peexe
import "std/os/win32_io.asm" as wio
import "std/os/time.asm" as clock
import "std/crypto/random.asm" as rng
import "std/mem.hydro" as mem
import "std/crypto/blake2s.hydro" as blake2s
import "std/crypto/fe25519.hydro" as fe
import "std/crypto/x25519.hydro" as x25519
import "std/crypto/chacha20_poly1305.hydro" as cc
import "std/crypto/noise_ikpsk2.hydro" as noise
import "transport.asm" as transport
import "peer.asm" as peer
import "transport_tests.asm" as transport_tests
import "peer_tests.asm" as peer_tests

emit peexe.headers(machine=pe.PE_HOST_MACHINE, entry=main_entry, text_start=text_start, text_end=text_end, rdata_start=rdata_start, rdata_end=rdata_end, data_start=data_start, data_vsize=0x2000, import_rva=idt_start, import_size=idt_end - idt_start, iat_rva=iat_start, iat_size=iat_end - iat_start)

text_start:
	emit wio.text
	emit clock.text
	emit rng.text
	emit mem.text
	emit blake2s.text
	emit fe.text
	emit x25519.text
	emit cc.text
	emit noise.text
	emit transport.text
	emit peer.text
	emit transport_tests.text
	emit peer_tests.text

align 16
main_entry:
	frame save rbx, r12, outargs 32, locals(con: wio.WinConsole) align 16
		call transport_tests.run
		test rax, rax
		jz .transport_ok
		mov r12, rax
		lea rcx, [rsp + frame.con]
		call wio.con_init
		lea rcx, [rsp + frame.con]
		lea rdx, [rel s_transport_fail]
		call wio.con_puts
		lea rcx, [rsp + frame.con]
		mov rdx, r12
		call wio.con_put_i64
		lea rcx, [rsp + frame.con]
		lea rdx, [rel s_newline]
		call wio.con_puts
		mov rcx, r12
		call wio.exit_process
	.transport_ok:
		call peer_tests.run
		test rax, rax
		jz .peer_ok
		mov r12, rax
		lea rcx, [rsp + frame.con]
		call wio.con_init
		lea rcx, [rsp + frame.con]
		lea rdx, [rel s_peer_fail]
		call wio.con_puts
		lea rcx, [rsp + frame.con]
		mov rdx, r12
		call wio.con_put_i64
		lea rcx, [rsp + frame.con]
		lea rdx, [rel s_newline]
		call wio.con_puts
		mov rcx, r12
		call wio.exit_process
	.peer_ok:
		lea rcx, [rsp + frame.con]
		call wio.con_init
		lea rcx, [rsp + frame.con]
		lea rdx, [rel s_pass]
		call wio.con_puts
		xor ecx, ecx
		call wio.exit_process
	end
	ret

align 0x1000
text_end:

rdata_start:
iat_start:
	emit wio.iat
	emit clock.iat
	emit rng.iat
iat_end:

idt_start:
	emit wio.idt
	emit clock.idt
	emit rng.idt
	fill 20, 0
idt_end:

	emit wio.rdata
	emit clock.rdata
	emit rng.rdata
	emit transport_tests.rodata

s_pass:
	cstr "SILPHROAD_WIN64_PEER_TRANSPORT_OK\n"
s_transport_fail:
	cstr "SILPHROAD_WIN64_TRANSPORT_FAIL rc="
s_peer_fail:
	cstr "SILPHROAD_WIN64_PEER_FAIL rc="
s_newline:
	cstr "\n"

align 0x1000
rdata_end:

data_start:
	fill 0x200, 0
