#!/bin/sh
# tests/windows/check.sh — Repeatable Windows x64 cross-build and runtime check for
# Silphroad's pure Link tests (tests/transport.hydro and tests/peer.hydro).
#
# It compiles the Win64 assembly with Hydro and Sapphire, builds
# tests/windows/peer_transport.asm into a PE32+ console executable, verifies the PE
# header, then runs it under an isolated Wine prefix and/or in the local Windows lab VM.
#
# Usage:
#   sh tests/windows/check.sh [OUTPUT_DIR]     (default: build/windows)
#
# Environment:
#   SAPPHIRE_ROOT          Sapphire+Hydro checkout (default ~/Sharkk/sapphire-wt/silphroad)
#   SILPHROAD_WINE=0       skip the Wine run (default: run if wine is installed)
#   SILPHROAD_REQUIRE_WINE=1 fail when wine is unavailable
#   SILPHROAD_WINDOWS_VM   auto (default if the lab VM is reachable), 1 (require) or 0 (skip)
#   SILPHROAD_WINDOWS_LAB  Windows lab directory (default ~/.local/share/sapphire/windows)
#
# Exit status is 0 only if the build, PE check and every enabled runtime check pass.
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SAPPHIRE_ROOT=${SAPPHIRE_ROOT:-$HOME/Sharkk/sapphire-wt/silphroad}
HYDRO="$SAPPHIRE_ROOT/hydro"
SAPPHIRE="$SAPPHIRE_ROOT/sapphire"
OUT=${1:-$ROOT/build/windows}
ASM_DIR="$OUT/asm"
EXE="$OUT/silphroad-peer-transport.exe"
EXPECT="SILPHROAD_WIN64_PEER_TRANSPORT_OK"

if [ ! -x "$HYDRO" ] || [ ! -x "$SAPPHIRE" ]; then
	echo "FAIL: Sapphire/Hydro not found under SAPPHIRE_ROOT=$SAPPHIRE_ROOT" >&2
	echo "Set SAPPHIRE_ROOT to the Sapphire checkout (see README.md)" >&2
	exit 1
fi

mkdir -p "$ASM_DIR"

echo "== Cross-build win64_x64 modules =="
compile() {
	"$HYDRO" compile --reproducible -t win64_x64 "$ROOT/$1" -I "$SAPPHIRE_ROOT" -I "$ASM_DIR" -o "$ASM_DIR/$2"
}
compile src/link/transport.hydro transport.asm
compile src/link/peer.hydro peer.asm
compile tests/transport.hydro transport_tests.asm
compile tests/peer.hydro peer_tests.asm

"$SAPPHIRE" build --target win64_x64 -I "$SAPPHIRE_ROOT" -I "$ASM_DIR" \
	"$ROOT/tests/windows/peer_transport.asm" -o "$EXE"
echo "built: $EXE ($(wc -c < "$EXE" | tr -d ' ') bytes)"

echo "== Verify PE32+ x86-64 header =="
mz=$(dd if="$EXE" bs=1 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')
if [ "$mz" != "4d5a" ]; then
	echo "FAIL: missing DOS MZ signature (got $mz)" >&2
	exit 1
fi
lfanew=$(od -An -td4 -j60 -N4 "$EXE" | tr -d ' ')
machine=$(od -An -tx2 -j$((lfanew + 4)) -N2 "$EXE" | tr -d ' \n')
if [ "$machine" != "8664" ]; then
	echo "FAIL: PE machine is not x86-64 (got $machine)" >&2
	exit 1
fi
echo "PASS: PE32+ executable for x86-64 (MZ, machine 0x8664)"

run_wine() {
	if [ "${SILPHROAD_WINE:-1}" = 0 ]; then
		echo "SKIP: Wine run disabled (SILPHROAD_WINE=0)"
		return 0
	fi
	if ! command -v wine >/dev/null 2>&1; then
		if [ "${SILPHROAD_REQUIRE_WINE:-0}" = 1 ]; then
			echo "FAIL: SILPHROAD_REQUIRE_WINE=1 but wine is unavailable" >&2
			return 1
		fi
		echo "SKIP: wine is not installed"
		return 0
	fi
	echo "== Run under isolated Wine prefix =="
	prefix=$(mktemp -d "${TMPDIR:-/tmp}/silphroad-wine.XXXXXX")
	log=$(mktemp "${TMPDIR:-/tmp}/silphroad-wine-log.XXXXXX")
	set +e
	WINEPREFIX="$prefix/wine" WINEDEBUG=-all WINEDLLOVERRIDES='mscoree,mshtml=' \
		timeout 300 wine "$EXE" >"$log" 2>&1
	rc=$?
	set -e
	WINEPREFIX="$prefix/wine" timeout 30 wineserver -w || rc=1
	rm -rf "$prefix"
	cat "$log"
	if [ "$rc" -ne 0 ]; then
		rm -f "$log"
		echo "FAIL: Wine run exited $rc" >&2
		return 1
	fi
	if ! grep -qx "$EXPECT" "$log"; then
		rm -f "$log"
		echo "FAIL: Wine output did not contain $EXPECT" >&2
		return 1
	fi
	rm -f "$log"
	echo "PASS: Wine run exited 0 and printed $EXPECT"
}

vm_available() {
	lab=${SILPHROAD_WINDOWS_LAB:-$HOME/.local/share/sapphire/windows}
	[ -x "$lab/guest.py" ] && [ -d "$lab/shared" ] && [ -S "$lab/storage/qga.sock" ] || return 1
	command -v podman >/dev/null 2>&1 || return 1
	podman ps --format '{{.Names}} {{.Status}}' 2>/dev/null | grep -q '^sapphire-windows Up'
}

run_vm() {
	mode=${SILPHROAD_WINDOWS_VM:-auto}
	if [ "$mode" = 0 ]; then
		echo "SKIP: Windows VM run disabled (SILPHROAD_WINDOWS_VM=0)"
		return 0
	fi
	if ! vm_available; then
		if [ "$mode" = 1 ]; then
			echo "FAIL: SILPHROAD_WINDOWS_VM=1 but the Windows lab VM is unavailable" >&2
			return 1
		fi
		echo "SKIP: Windows lab VM is not running"
		return 0
	fi
	echo "== Run in Windows 11 lab VM (guest agent) =="
	lab=${SILPHROAD_WINDOWS_LAB:-$HOME/.local/share/sapphire/windows}
	stage=$(mktemp -d "$lab/shared/silphroad-check.XXXXXX")
	name=$(basename "$stage")
	cp "$EXE" "$stage/silphroad-peer-transport.exe"
	chmod 755 "$stage"
	chmod 644 "$stage/silphroad-peer-transport.exe"
	ps="$stage/run.ps1"
	cat > "$ps" <<EOF
\$ErrorActionPreference = 'Stop'
\$dest = Join-Path 'C:\\Sapphire' '$name'
try {
	New-Item -ItemType Directory -Path \$dest -Force | Out-Null
	Copy-Item -LiteralPath '\\\\host.lan\\Data\\$name\\silphroad-peer-transport.exe' -Destination (Join-Path \$dest 'silphroad-peer-transport.exe')
	& (Join-Path \$dest 'silphroad-peer-transport.exe')
	exit \$LASTEXITCODE
} finally {
	if (Test-Path \$dest) { Remove-Item -LiteralPath \$dest -Recurse -Force }
}
EOF
	log=$(mktemp "${TMPDIR:-/tmp}/silphroad-vm.XXXXXX")
	set +e
	"$lab/guest.py" --timeout 120 "$ps" > "$log" 2>&1
	rc=$?
	set -e
	cat "$log"
	rm -rf "$stage"
	if [ "$rc" -ne 0 ]; then
		rm -f "$log"
		echo "FAIL: Windows VM run exited $rc" >&2
		return 1
	fi
	if ! grep -qx "$EXPECT" "$log"; then
		rm -f "$log"
		echo "FAIL: Windows VM output did not contain $EXPECT" >&2
		return 1
	fi
	rm -f "$log"
	echo "PASS: Windows VM run exited 0 and printed $EXPECT"
}

status=0
run_wine || status=1
run_vm || status=1
if [ "$status" -ne 0 ]; then
	echo "FAILED: Silphroad Windows x64 peer/transport checks" >&2
	exit 1
fi
echo "ALL WINDOWS X64 CHECKS PASSED: tests/windows/check.sh"
