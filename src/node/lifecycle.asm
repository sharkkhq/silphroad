module_version 0, 1, 0

// hydro: function script(): *const u8
contract script
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

region text, align=16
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
