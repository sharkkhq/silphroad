module_version 0, 1, 0
import "std/abi/linux.asm" as sys

if_arch x86
	_SYS_GETSOCKOPT = 55
elseif_arch aarch64
	_SYS_GETSOCKOPT = 209
end

// hydro: function doctor(): *const u8
contract doctor
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function firewall(): *const u8
contract firewall
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function installer(): *const u8
contract installer
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function socket(): i64
contract socket
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function connect(fd: i64): i64
contract connect
	inputs abi.arg0
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function credentials(fd: i64, out: *u32, length: *u32): i64
contract credentials
	inputs abi.arg0, abi.arg1, abi.arg2
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

// hydro: function script(): *const u8
contract script
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

region text, align=16
socket:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
		a0 = 1 // AF_UNIX
		movi @a1, sys.SOCK_STREAM | sys.SOCK_CLOEXEC
		a2 = 0
		sys_trap sys.SYS_SOCKET
		ret
	end
connect:
	do
		let a1 @ abi.arg1, a2 @ abi.arg2
		addr @a1, endpoint
		a2 = 30
		sys_trap sys.SYS_CONNECT
		ret
	end
endpoint:
	byte 1, 0, "/run/silphroad-control.sock", 0
align 4
credentials:
	do
		let a1 @ abi.arg1, a2 @ abi.arg2, a4 @ abi.arg4
		a4 = a2
		if_arch x86
			mov r10, @a1
		elseif_arch aarch64
			mov x3, @a1
		end
		a1 = 1 // SOL_SOCKET
		a2 = 17 // SO_PEERCRED
		sys_trap _SYS_GETSOCKOPT
		ret
	end
doctor:
	do
		let ptr @ abi.ret0
		addr @ptr, doctor_source
		ret
	end
doctor_source:
	incbin "src/node/doctor.sh"
	byte 0
align 4
firewall:
	do
		let ptr @ abi.ret0
		addr @ptr, firewall_source
		ret
	end
firewall_source:
	incbin "src/node/firewall.sh"
	byte 0
align 4
installer:
	do
		let ptr @ abi.ret0
		addr @ptr, install_source
		ret
	end
install_source:
	incbin "src/node/install.sh"
	byte 0
align 4
script:
	do
		let ptr @ abi.ret0
		addr @ptr, source
		ret
	end
source:
	incbin "src/node/client.sh"
	byte 0
end
