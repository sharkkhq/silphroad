SAPPHIRE_ROOT ?= $(HOME)/Sharkk/sapphire-wt/silphroad
HYDRO := $(SAPPHIRE_ROOT)/hydro
SAPPHIRE := $(SAPPHIRE_ROOT)/sapphire

.PHONY: all road link test
all: road link
road: build/road.asm
link: build/link.asm build/transport.asm

build:
	mkdir -p $@

build/road.asm: src/road/membership.hydro
build/link.asm: src/link/derp.hydro
build/transport.asm: src/link/transport.hydro
build/road.asm build/link.asm build/transport.asm: $(HYDRO) | build
	$(HYDRO) compile $(filter %.hydro,$^) --reproducible -o $@

build/transport_tests.asm: tests/transport.hydro build/transport.asm
build/tests.asm: tests/main.hydro build/road.asm build/link.asm build/transport_tests.asm
build/tests.asm build/transport_tests.asm: $(HYDRO)
	$(HYDRO) compile $(filter %.hydro,$^) -I $(SAPPHIRE_ROOT) -I build --reproducible -o $@

build/tests: tests/main.asm build/tests.asm $(SAPPHIRE)
	$(SAPPHIRE) build $< -t sysv_x64 -I $(SAPPHIRE_ROOT) -I build -o $@
	chmod +x $@

test: build/tests
	./build/tests
