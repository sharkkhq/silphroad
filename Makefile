SAPPHIRE_ROOT ?= $(HOME)/Sharkk/sapphire-wt/silphroad
HYDRO := $(SAPPHIRE_ROOT)/hydro
SAPPHIRE := $(SAPPHIRE_ROOT)/sapphire
ARCH ?= $(shell uname -m)
ifeq ($(ARCH),aarch64)
TARGET := aapcs64
else ifeq ($(ARCH),x86_64)
TARGET := sysv_x64
else
$(error Unsupported architecture: $(ARCH))
endif

.PHONY: all road link test node integration mesh-integration windows-test dashboard-test install-integration _force_version
.PHONY: dashboard preview up-integration operator-integration dns-ssh-integration update-integration release-artifacts
all: road link node
ifeq ($(ARCH),x86_64)
all: dashboard
else
.PHONY: dashboard-unsupported
build/dashboard: dashboard-unsupported
dashboard-unsupported:
	$(error Dashboard downloads require ARCH=x86_64)
endif
dashboard: build/dashboard
preview: dashboard
	sh preview.sh
node: build/silphroad
road: build/store.asm
link: build/link.asm build/peer.asm build/discover.asm

build:
	mkdir -p $@

_force_version:

build/version.asm: _force_version VERSION scripts/gen_version.sh | build
	@sh scripts/gen_version.sh $@

build/road.asm: src/road/membership.hydro
build/map.asm: src/road/map.hydro
build/state.asm: src/road/state.hydro build/road.asm build/map.asm
build/discover.asm: src/link/discover.hydro
build/link.asm: src/link/derp.hydro
build/transport.asm: src/link/transport.hydro
build/peer.asm: src/link/peer.hydro build/transport.asm
build/store.asm: src/road/store.hydro build/state.asm
build/cli.asm: src/node/cli.hydro build/state.asm
build/directory.asm: src/node/directory.hydro build/state.asm build/transport.asm
build/dns.asm: src/node/dns.hydro build/directory.asm
build/admin.asm: src/node/admin.hydro build/store.asm build/cli.asm build/directory.asm build/version.asm
build/join.asm: src/node/join.hydro build/peer.asm build/cli.asm build/state.asm
build/hub.asm: src/node/hub.hydro build/join.asm build/store.asm build/directory.asm build/version.asm
build/mesh.asm: src/node/mesh.hydro build/peer.asm build/cli.asm build/state.asm build/directory.asm build/dns.asm build/version.asm
build/interface.asm: src/node/interface.hydro src/node/rtnetlink.asm build/cli.asm
build/control.asm: src/node/control.hydro src/node/lifecycle.asm build/cli.asm
build/ssh.asm: src/node/ssh.hydro build/control.asm build/directory.asm build/cli.asm
build/node.asm: src/node/main.hydro build/control.asm src/node/lifecycle.asm build/peer.asm build/discover.asm build/admin.asm build/hub.asm build/mesh.asm build/interface.asm build/directory.asm build/ssh.asm build/version.asm

build/auth.asm: src/dashboard/auth.hydro
build/request.asm: src/dashboard/request.hydro
build/api.asm: src/dashboard/api.hydro build/request.asm build/store.asm build/cli.asm build/directory.asm build/version.asm
build/dashboard.asm: src/dashboard/main.hydro src/dashboard/assets.asm build/auth.asm build/api.asm build/cli.asm build/version.asm
build/dashboard: src/dashboard/main.asm build/dashboard.asm build/auth.asm build/directory.asm build/version.asm build/silphroad dashboard/index.html dashboard/app.js dashboard/style.css dashboard/install.sh $(wildcard dashboard/fonts/*)

build/transport_tests.asm: tests/transport.hydro build/transport.asm
build/peer_tests.asm: tests/peer.hydro build/peer.asm
build/map_tests.asm: tests/map.hydro build/map.asm
build/state_tests.asm: tests/state.hydro build/state.asm
build/directory_tests.asm: tests/directory.hydro build/directory.asm build/state.asm build/transport.asm
build/dns_tests.asm: tests/dns.hydro build/dns.asm build/directory.asm
build/tests.asm: tests/main.hydro build/map_tests.asm build/state_tests.asm build/link.asm build/transport_tests.asm build/peer_tests.asm build/directory_tests.asm build/dns_tests.asm

build/%.asm: $(HYDRO) | build
	$(HYDRO) compile $(filter %.hydro,$^) -I $(SAPPHIRE_ROOT) -I build -I src/node -I src/dashboard --reproducible -o $@

build/silphroad: src/node/main.asm build/node.asm build/version.asm src/node/client.sh src/node/install.sh
build/tests: tests/main.asm build/tests.asm
build/.target-$(TARGET): | build
	rm -f build/.target-sysv_x64 build/.target-aapcs64
	touch $@

build/silphroad build/tests build/dashboard: $(SAPPHIRE) build/.target-$(TARGET)
	$(SAPPHIRE) build $(firstword $(filter %.asm,$^)) -t $(TARGET) -I $(SAPPHIRE_ROOT) -I build -I src/node -I src/dashboard -o $@.new
	chmod +x $@.new
	mv $@.new $@

test: build/tests node
	./build/tests
	sh tests/road.sh
	sh tests/discover.sh

integration: node
	sh tests/tunnel.sh

mesh-integration: node
	sh tests/mesh.sh

dashboard-test: dashboard
	node --check dashboard/app.js
	node tests/dashboard.mjs

up-integration: dashboard
	bash tests/up.sh

operator-integration: dashboard
	bash tests/operator.sh
	OPERATOR=1 bash tests/up.sh

dns-ssh-integration: node
	bash tests/dns_ssh.sh

install-integration: dashboard
	bash tests/install.sh

update-integration: dashboard
	bash tests/update.sh

windows-test:
	SAPPHIRE_ROOT="$(SAPPHIRE_ROOT)" sh tests/windows/check.sh

release-artifacts: node dashboard
	SILPHROAD_SKIP_BUILD=1 sh scripts/release.sh artifacts dist
