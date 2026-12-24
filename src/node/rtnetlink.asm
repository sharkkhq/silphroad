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
end
