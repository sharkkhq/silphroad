module_version 0, 1, 0

// hydro: function table(): *const u8
contract table
	inputs none
	outputs abi.ret0
	clobbers abi.volatile_gp, flags
	stack_max 0
	stack_net 0
end

region text, align=16
table:
	do
		let ptr @ abi.ret0
		addr @ptr, files
		ret
	end

// Asset records: exact URL, MIME type, bytes and length. Public downloads first.
align 8
files:
	qword installer_url, plain, installer, client - installer
	qword client_url, binary, client, index - client
	qword home, html, index, style - index
	qword style_url, css, style, app - style
	qword app_url, js, app, inter - app
	qword inter_url, font, inter, serif - inter
	qword serif_url, font, serif, mono - serif
	qword mono_url, font, mono, icons - mono
	qword icons_url, font, icons, inter_license - icons
	qword inter_txt, plain, inter_license, serif_license - inter_license
	qword serif_txt, plain, serif_license, mono_license - serif_license
	qword mono_txt, plain, mono_license, icons_license - mono_license
	qword icons_txt, plain, icons_license, stop - icons_license
	qword 0, 0, 0, 0
plain: byte "text/plain", 0
binary: byte "application/octet-stream", 0
html: byte "text/html", 0
css: byte "text/css", 0
js: byte "text/javascript", 0
font: byte "font/woff2", 0
installer_url: byte "/install.sh", 0
client_url: byte "/silphroad-linux-x86_64", 0
home: byte "/", 0
style_url: byte "/style.css", 0
app_url: byte "/app.js", 0
inter_url: byte "/fonts/inter.woff2", 0
serif_url: byte "/fonts/source-serif-4.woff2", 0
mono_url: byte "/fonts/source-code-pro.woff2", 0
icons_url: byte "/fonts/phosphor.woff2", 0
inter_txt: byte "/fonts/inter-LICENSE.txt", 0
serif_txt: byte "/fonts/source-serif-4-LICENSE.txt", 0
mono_txt: byte "/fonts/source-code-pro-LICENSE.txt", 0
icons_txt: byte "/fonts/phosphor-LICENSE.txt", 0
installer:
	incbin "dashboard/install.sh"
client:
	incbin "build/silphroad"
index:
	incbin "dashboard/index.html"
style:
	incbin "dashboard/style.css"
app:
	incbin "dashboard/app.js"
inter:
	incbin "dashboard/fonts/inter.woff2"
serif:
	incbin "dashboard/fonts/source-serif-4.woff2"
mono:
	incbin "dashboard/fonts/source-code-pro.woff2"
icons:
	incbin "dashboard/fonts/phosphor.woff2"
inter_license:
	incbin "dashboard/fonts/inter-LICENSE.txt"
serif_license:
	incbin "dashboard/fonts/source-serif-4-LICENSE.txt"
mono_license:
	incbin "dashboard/fonts/source-code-pro-LICENSE.txt"
icons_license:
	incbin "dashboard/fonts/phosphor-LICENSE.txt"
stop:
end
