.DELETE_ON_ERROR:

ifneq ($(wildcard $(HOME)/Sharkk/sapphire/.),)
SAPPHIRE_ROOT ?= $(HOME)/Sharkk/sapphire
else ifneq ($(wildcard ../sapphire/.),)
SAPPHIRE_ROOT ?= ../sapphire
else ifneq ($(wildcard $(HOME)/Sharkk/sapphire-wt/silphroad/.),)
SAPPHIRE_ROOT ?= $(HOME)/Sharkk/sapphire-wt/silphroad
else
SAPPHIRE_ROOT ?= $(HOME)/Sharkk/sapphire
endif
ifneq ($(wildcard $(SAPPHIRE_ROOT)/bin/sapphire),)
SAPPHIRE_BIN_DIR := $(SAPPHIRE_ROOT)/bin
else
SAPPHIRE_BIN_DIR := $(SAPPHIRE_ROOT)
endif
HYDRO ?= $(SAPPHIRE_BIN_DIR)/hydro
SAPPHIRE ?= $(SAPPHIRE_BIN_DIR)/sapphire
RAW_ARCH := $(if $(ARCH),$(ARCH),$(shell uname -m))
ifeq ($(RAW_ARCH),arm64)
ARCH := aarch64
else ifeq ($(RAW_ARCH),amd64)
ARCH := x86_64
else
ARCH := $(RAW_ARCH)
endif
ifeq ($(ARCH),aarch64)
TARGET := aapcs64
else ifeq ($(ARCH),x86_64)
TARGET := sysv_x64
else
$(error Unsupported architecture: $(ARCH))
endif

.PHONY: all road link test node integration mesh-integration tun-persistence windows-test dashboard-test install-integration _force_version
.PHONY: dashboard preview firewall-integration up-integration operator-integration dns-ssh-integration update-integration release-artifacts
.PHONY: check release-artifacts-all ci-test standalone-integration diagnostics-integration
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
build/manifest.asm: src/road/manifest.hydro build/state.asm
build/standalone.asm: src/node/standalone.hydro build/manifest.asm build/cli.asm
build/manifest_tests.asm: tests/manifest.hydro build/manifest.asm
build/cli.asm: src/node/cli.hydro build/state.asm
build/directory.asm: src/node/directory.hydro build/state.asm build/transport.asm
build/ipv6.asm: src/node/ipv6.hydro
build/ipc.asm: src/node/ipc.hydro build/cli.asm
build/dns.asm: src/node/dns.hydro build/directory.asm build/ipv6.asm
build/admin.asm: src/node/admin.hydro build/ipc.asm build/services.asm build/store.asm build/cli.asm build/directory.asm build/version.asm
build/join.asm: src/node/join.hydro build/peer.asm build/cli.asm build/state.asm
build/relay_tcp.asm: src/node/relay_tcp.hydro build/transport.asm
build/hub.asm: src/node/hub.hydro build/join.asm build/store.asm build/directory.asm build/version.asm build/relay_tcp.asm
build/services.asm: src/node/services.hydro build/directory.asm build/state.asm
build/ping.asm: src/node/ping.hydro build/cli.asm src/node/lifecycle.asm
build/mesh.asm: src/node/mesh.hydro build/admin.asm build/ipc.asm build/ipv6.asm build/interface.asm build/ping.asm build/manifest.asm build/services.asm build/peer.asm build/cli.asm build/state.asm build/directory.asm build/dns.asm build/version.asm build/relay_tcp.asm
build/interface.asm: src/node/interface.hydro src/node/rtnetlink.asm build/cli.asm build/ipv6.asm
build/control.asm: src/node/control.hydro src/node/lifecycle.asm build/cli.asm
build/ssh.asm: src/node/ssh.hydro build/control.asm build/directory.asm build/cli.asm
build/node.asm: src/node/main.hydro build/standalone.asm build/control.asm src/node/lifecycle.asm build/peer.asm build/discover.asm build/admin.asm build/hub.asm build/mesh.asm build/interface.asm build/directory.asm build/ssh.asm build/version.asm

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
build/services_tests.asm: tests/services.hydro build/services.asm
build/ipc_tests.asm: tests/ipc.hydro build/ipc.asm build/ipv6_tests.asm build/tests.asm
build/ipv6_tests.asm: tests/ipv6.hydro build/ipv6.asm
build/dns_tests.asm: tests/dns.hydro build/dns.asm build/directory.asm
build/mesh_tests.asm: tests/mesh.hydro build/mesh.asm build/hub.asm
build/tests.asm: tests/main.hydro build/mesh_tests.asm build/manifest_tests.asm build/services_tests.asm build/map_tests.asm build/state_tests.asm build/link.asm build/transport_tests.asm build/peer_tests.asm build/directory_tests.asm build/dns_tests.asm

build/%.asm: $(HYDRO) | build
	$(HYDRO) compile $(filter %.hydro,$^) -I $(SAPPHIRE_ROOT) -I build -I src/node -I src/dashboard --reproducible -o $@.tmp
	mv $@.tmp $@

build/silphroad: src/node/main.asm build/node.asm build/version.asm src/node/client.sh src/node/install.sh src/node/firewall.sh src/node/doctor.sh
build/tests: tests/main.asm build/tests.asm build/ipc_tests.asm build/ipv6_tests.asm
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
	bash tests/overview.sh
	bash tests/doctor.sh
	bash tests/firewall.sh
	bash tests/json.sh
	bash tests/everyday.sh
	sh tests/p1_ops.sh

integration: node
	sh tests/tunnel.sh

mesh-integration: node
	sh tests/mesh.sh

tun-persistence: node
	sh tests/tun_persist.sh

standalone-integration: node
	bash tests/standalone.sh

dashboard-test: dashboard
	node --check dashboard/app.js
	node tests/dashboard.mjs

up-integration: dashboard
	bash tests/up.sh

diagnostics-integration: dashboard
	sh tests/p1_ops.sh
	DIAGNOSTICS=1 OPERATOR=1 bash tests/up.sh

firewall-integration: dashboard
	FIREWALL=1 bash tests/up.sh

operator-integration: dashboard
	bash tests/bootstrap.sh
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

ifeq ($(ARCH),x86_64)
release-artifacts: node dashboard
else
release-artifacts: node
endif
	ARCH="$(ARCH)" SILPHROAD_SKIP_BUILD=1 sh scripts/release.sh artifacts dist

check: $(SAPPHIRE) node build/dashboard.asm
	$(SAPPHIRE) check --target sysv_x64 --failures-only -I $(SAPPHIRE_ROOT) -I build -I src/node -I src/dashboard src/node/main.asm
	$(SAPPHIRE) check --target aapcs64 --failures-only -I $(SAPPHIRE_ROOT) -I build -I src/node -I src/dashboard src/node/main.asm
	$(SAPPHIRE) check --target sysv_x64 --failures-only -I $(SAPPHIRE_ROOT) -I build -I src/node -I src/dashboard src/dashboard/main.asm

release-artifacts-all:
	SAPPHIRE_ROOT="$(SAPPHIRE_ROOT)" HYDRO="$(HYDRO)" SAPPHIRE="$(SAPPHIRE)" sh scripts/release.sh artifacts-all dist

ci-test:
	PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -p 'test_*.py' -v
