#!/bin/sh
set -eu

TMP=$(mktemp -d "${TMPDIR:-/tmp}/silphroad-discover.XXXXXX")
cleanup() {
	if [ -n "${server_pid:-}" ]; then
		kill "$server_pid" 2>/dev/null || :
		wait "$server_pid" 2>/dev/null || :
	fi
	rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

cat > "$TMP/stun_fixture.py" <<'PY'
import socket
import struct
import sys
import time

COOKIE = bytes.fromhex("2112a442")

def pad4(data):
    return data + b"\x00" * ((4 - len(data) % 4) % 4)

def attr(kind, value):
    return struct.pack(">HH", kind, len(value)) + pad4(value)

def message(msg_type, txid, body):
    return struct.pack(">HH", msg_type, len(body)) + COOKIE + txid + body

def xor_mapped_v4(port, addr, txid):
    key = COOKIE + txid
    head = struct.pack(">BBH", 0, 1, port ^ 0x2112)
    return attr(0x0020, head + bytes(x ^ y for x, y in zip(addr, key)))

def mapped_v4(port, addr):
    return attr(0x0001, struct.pack(">BBH", 0, 1, port) + addr)

def xor_mapped_v6(port, addr, txid):
    key = COOKIE + txid
    head = struct.pack(">BBH", 0, 2, port ^ 0x2112)
    return attr(0x0020, head + bytes(x ^ y for x, y in zip(addr, key)))

mode = sys.argv[1]
family = socket.AF_INET6 if len(sys.argv) > 3 and sys.argv[3] == "v6" else socket.AF_INET
sock = socket.socket(family, socket.SOCK_DGRAM)
if family == socket.AF_INET6:
    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    sock.bind(("::1", 0))
else:
    sock.bind(("127.0.0.1", 0))
stdout = sys.stdout
stdout.write("%d\n" % sock.getsockname()[1])
stdout.flush()

sock.settimeout(float(sys.argv[2]))
try:
    while True:
        data, peer = sock.recvfrom(2048)
        if len(data) < 20:
            continue
        _msg_type, _length, _cookie = struct.unpack(">HHI", data[:8])
        txid = data[8:20]
        if family == socket.AF_INET6:
            peer_ip = socket.inet_pton(socket.AF_INET6, peer[0])
            reply = xor_mapped_v6(peer[1], peer_ip, txid)
        else:
            peer_ip = socket.inet_aton(peer[0])
            reply = xor_mapped_v4(peer[1], peer_ip, txid)
        if mode == "ok":
            sock.sendto(message(0x0101, txid, reply), peer)
        elif mode == "error":
            body = attr(0x0009, struct.pack(">HBB", 0, 4, 0) + b"Bad")
            sock.sendto(message(0x0111, txid, body), peer)
        elif mode == "bad_txid":
            wrong = bytes([txid[0] ^ 1]) + txid[1:]
            sock.sendto(message(0x0101, wrong, reply), peer)
        elif mode == "wrong_origin":
            other = socket.socket(family, socket.SOCK_DGRAM)
            if family == socket.AF_INET6:
                other.bind(("::1", 0))
            else:
                other.bind(("127.0.0.1", 0))
            other.sendto(message(0x0101, txid, reply), peer)
            other.close()
        elif mode == "mapped":
            if family == socket.AF_INET6:
                continue
            sock.sendto(message(0x0101, txid, mapped_v4(peer[1], peer_ip)), peer)
        elif mode == "spoof_then_ok":
            wrong = bytes([txid[0] ^ 1]) + txid[1:]
            sock.sendto(message(0x0101, wrong, xor_mapped_v4(9, socket.inet_aton("10.0.0.1"), txid)), peer)
            time.sleep(0.05)
            sock.sendto(message(0x0101, txid, reply), peer)
        elif mode == "garbage_then_ok":
            sock.sendto(b"not stun", peer)
            time.sleep(0.05)
            sock.sendto(message(0x0101, txid, reply), peer)
        elif mode == "silent":
            pass
except socket.timeout:
    pass
PY

start_server() {
	mode=$1
	wait_s=$2
	shift 2
	rm -f "$TMP/port"
	python3 "$TMP/stun_fixture.py" "$mode" "$wait_s" "$@" > "$TMP/port" &
	server_pid=$!
	i=0
	while [ ! -s "$TMP/port" ]; do
		i=$((i + 1))
		if [ "$i" -gt 100 ]; then
			echo "fixture server did not start" >&2
			exit 1
		fi
		sleep .02
	done
	port=$(cat "$TMP/port")
}

stop_server() {
	kill "$server_pid" 2>/dev/null || :
	wait "$server_pid" 2>/dev/null || :
	server_pid=
}

fail() {
	echo "FAIL: $1" >&2
	if [ -s "$TMP/err" ]; then
		echo "stderr: $(cat "$TMP/err")" >&2
	fi
	exit 1
}

run_expect() {
	mode=$1
	expect_rc=$2
	bind=$3
	expect_out=$4
	start_server "$mode" 5
	set +e
	out=$(./build/silphroad discover "$bind" "127.0.0.1:$port" 2> "$TMP/err")
	rc=$?
	set -e
	stop_server
	if [ "$rc" -ne "$expect_rc" ]; then
		fail "$mode: expected rc $expect_rc, got $rc"
	fi
	if [ "$expect_out" = "ANY" ]; then
		case "$out" in
			127.0.0.1:[1-9]*) ;;
			*) fail "$mode: unexpected output [$out]" ;;
		esac
	elif [ "$out" != "$expect_out" ]; then
		fail "$mode: expected output [$expect_out], got [$out]"
	fi
	if [ "$expect_rc" -ne 0 ] && [ ! -s "$TMP/err" ]; then
		fail "$mode: expected a diagnostic on stderr"
	fi
}

run_expect ok 0 127.0.0.1:0 ANY
echo "PASS: IPv4 XOR-MAPPED-ADDRESS discovery"
run_expect mapped 0 127.0.0.1:0 ANY
echo "PASS: IPv4 MAPPED-ADDRESS fallback"
run_expect spoof_then_ok 0 127.0.0.1:0 ANY
echo "PASS: ignores mismatched transaction ID before valid reply"
run_expect garbage_then_ok 0 127.0.0.1:0 ANY
echo "PASS: ignores malformed datagrams before valid reply"
run_expect error 6 127.0.0.1:0 ""
echo "PASS: STUN error response is rejected"
start_server silent 4
start=$(date +%s)
set +e
out=$(./build/silphroad discover 127.0.0.1:0 "127.0.0.1:$port" 2> "$TMP/err")
rc=$?
set -e
stop_server
end=$(date +%s)
elapsed=$((end - start))
if [ "$rc" -ne 5 ]; then
	fail "silent: expected rc 5, got $rc"
fi
if [ "$out" != "" ]; then
	fail "silent: expected no output, got [$out]"
fi
if [ "$elapsed" -lt 2 ] || [ "$elapsed" -gt 6 ]; then
	fail "silent: expected bounded ~3s timeout, took ${elapsed}s"
fi
echo "PASS: silent server times out in about 3s (${elapsed}s)"

for mode in bad_txid wrong_origin; do
	run_expect "$mode" 5 127.0.0.1:0 ""
	echo "PASS: $mode is rejected and times out"
done

# IPv6 fixture (skipped only if the host has no IPv6 loopback stack).
if python3 - "$TMP/stun_fixture.py" <<'PY'
import socket, sys
try:
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.bind(("::1", 0))
    s.close()
except OSError:
    sys.exit(1)
sys.exit(0)
PY
then
	rm -f "$TMP/port"
	python3 "$TMP/stun_fixture.py" ok 5 v6 > "$TMP/port" &
	server_pid=$!
	i=0
	while [ ! -s "$TMP/port" ]; do
		i=$((i + 1))
		if [ "$i" -gt 100 ]; then
			echo "IPv6 fixture server did not start" >&2
			exit 1
		fi
		sleep .02
	done
	port=$(cat "$TMP/port")
	set +e
	out=$(./build/silphroad discover "[::1]:0" "[::1]:$port" 2> "$TMP/err")
	rc=$?
	set -e
	stop_server
	if [ "$rc" -ne 0 ]; then
		fail "ipv6: expected rc 0, got $rc"
	fi
	if [ "$out" = "" ]; then
		fail "ipv6: expected a mapped endpoint"
	fi
	case "$out" in
		"[::1]:"*) ;;
		*) fail "ipv6: unexpected output [$out]" ;;
	esac
	echo "PASS: IPv6 XOR-MAPPED-ADDRESS discovery"
fi

# Argument validation must fail fast without any server.
set +e
out=$(./build/silphroad discover bad "127.0.0.1:3478" 2> "$TMP/err")
rc=$?
set -e
if [ "$rc" -ne 1 ] || [ "$out" != "" ]; then
	fail "invalid bind should fail with code 1, got rc=$rc out=[$out]"
fi
echo "PASS: invalid bind address is rejected"

set +e
out=$(./build/silphroad discover "127.0.0.1:0" "127.0.0.1:0" 2> "$TMP/err")
rc=$?
set -e
if [ "$rc" -ne 1 ] || [ "$out" != "" ]; then
	fail "zero server port should fail with code 1, got rc=$rc out=[$out]"
fi
echo "PASS: zero server port is rejected"

set +e
out=$(./build/silphroad discover "127.0.0.1:0" "not-an-endpoint" 2> "$TMP/err")
rc=$?
set -e
if [ "$rc" -ne 1 ] || [ "$out" != "" ]; then
	fail "invalid server should fail with code 1, got rc=$rc out=[$out]"
fi
echo "PASS: invalid server address is rejected"

set +e
out=$(./build/silphroad discover "127.0.0.1:0" "[::1]:3478" 2> "$TMP/err")
rc=$?
set -e
if [ "$rc" -ne 1 ] || [ "$out" != "" ]; then
	fail "family mismatch should fail with code 1, got rc=$rc out=[$out]"
fi
echo "PASS: address family mismatch is rejected"

echo "ALL TESTS PASSED: tests/discover.sh"
