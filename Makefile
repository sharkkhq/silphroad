SAPPHIRE_ROOT ?= $(HOME)/Sharkk/sapphire
HYDRO := $(SAPPHIRE_ROOT)/hydro
SAPPHIRE := $(SAPPHIRE_ROOT)/sapphire

.PHONY: all road link test
all: road link
road: build/road.asm
link: build/link.asm

build:
	mkdir -p $@

build/road.asm: src/road/membership.hydro
build/link.asm: src/link/derp.hydro
build/road.asm build/link.asm: $(HYDRO) | build
	$(HYDRO) compile $(filter %.hydro,$^) --reproducible -o $@

build/tests.asm: tests/main.hydro build/road.asm build/link.asm $(HYDRO)
	$(HYDRO) compile $< -I build --reproducible -o $@

build/tests: tests/main.asm build/tests.asm $(SAPPHIRE)
	$(SAPPHIRE) build $< -t sysv_x64 -I build -o $@
	chmod +x $@

test: build/tests
	./build/tests
