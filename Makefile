SAPPHIRE_ROOT ?= $(HOME)/Sharkk/sapphire-wt/silphroad
HYDRO := $(SAPPHIRE_ROOT)/hydro
SAPPHIRE := $(SAPPHIRE_ROOT)/sapphire

.PHONY: all road link test node integration
all: road link node
node: build/silphroad
road: build/road.asm
link: build/link.asm build/peer.asm

build:
	mkdir -p $@

build/road.asm: src/road/membership.hydro
build/link.asm: src/link/derp.hydro
build/transport.asm: src/link/transport.hydro
build/peer.asm: src/link/peer.hydro build/transport.asm
build/node.asm: src/node/main.hydro build/peer.asm

build/transport_tests.asm: tests/transport.hydro build/transport.asm
build/peer_tests.asm: tests/peer.hydro build/peer.asm
build/tests.asm: tests/main.hydro build/road.asm build/link.asm build/transport_tests.asm build/peer_tests.asm

build/road.asm build/link.asm build/transport.asm build/peer.asm build/node.asm \
  build/tests.asm build/transport_tests.asm build/peer_tests.asm: $(HYDRO) | build
	$(HYDRO) compile $(filter %.hydro,$^) -I $(SAPPHIRE_ROOT) -I build --reproducible -o $@

build/silphroad: src/node/main.asm build/node.asm
build/tests: tests/main.asm build/tests.asm
build/silphroad build/tests: $(SAPPHIRE)
	$(SAPPHIRE) build $(firstword $(filter %.asm,$^)) -t sysv_x64 -I $(SAPPHIRE_ROOT) -I build -o $@
	chmod +x $@

test: build/tests
	./build/tests

integration: node
	sh tests/tunnel.sh
