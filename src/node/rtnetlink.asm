module_version 0, 1, 0
import "std/abi/linux.asm" as sys

// hydro: function open(): i64
contract open
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 16
	stack_net 0
end

// hydro: function monitor(): i64
contract monitor
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 16
	stack_net 0
end

// hydro: function subscribe(fd: i64): i64
contract subscribe
	inputs abi.arg0
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 16
	stack_net 0
end

region text, align=16
open:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
		a0 = 16 // AF_NETLINK
		movi @a1, sys.SOCK_DGRAM | sys.SOCK_CLOEXEC
		a2 = 0 // NETLINK_ROUTE
		sys_trap sys.SYS_SOCKET
		ret
	end
monitor:
	do
		let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
		a0 = 16
		movi @a1, sys.SOCK_DGRAM | sys.SOCK_CLOEXEC | sys.SOCK_NONBLOCK
		a2 = 0
		sys_trap sys.SYS_SOCKET
		ret
	end
subscribe:
	do
		let a1 @ abi.arg1, a2 @ abi.arg2
		addr @a1, groups
		a2 = 12
		sys_trap sys.SYS_BIND
		ret
	end
align 4
groups:
	// sockaddr_nl: AF_NETLINK, kernel-assigned port, LINK | IPV4/IPV6 IFADDR & ROUTE (0x0551)
	byte 16, 0, 0, 0, 0, 0, 0, 0, 0x51, 0x05, 0, 0
end
