#!/bin/sh
exec unshare -Urnm sh -eu <<'ISOLATED'
mount --make-rprivate /
mount -t tmpfs tmpfs /run
mkdir /run/netns
ip netns add other
ip link add left type veth peer name right netns other
ip addr add 192.0.2.1/30 dev left
ip link set left up
ip -n other addr add 192.0.2.2/30 dev right
ip -n other link set right up

bin=$PWD/build/silphroad
umask 077
$bin genkey > /run/a.key
$bin genkey > /run/b.key
a=$($bin pubkey < /run/a.key)
b=$($bin pubkey < /run/b.key)
cleanup() {
	if [ -n "${client:-}" ]; then kill "$client" 2>/dev/null || :; fi
	if [ -n "${server:-}" ]; then kill "$server" 2>/dev/null || :; fi
	wait 2>/dev/null || :
}
trap cleanup EXIT

wait_link() {
	i=0
	until ip "$@" link show dev sr0 >/dev/null 2>&1; do
		i=$((i + 1))
		if [ "$i" -gt 100 ]; then echo 'TUN did not appear' >&2; exit 1; fi
		sleep .02
	done
}

wait_no_link() {
	i=0
	while ip "$@" link show dev sr0 >/dev/null 2>&1; do
		i=$((i + 1))
		if [ "$i" -gt 100 ]; then echo 'TUN did not disappear' >&2; exit 1; fi
		sleep .02
	done
}

is_running() {
	kill -0 "$1" 2>/dev/null
}

wait_exit() {
	i=0
	while is_running "$1"; do
		i=$((i + 1))
		if [ "$i" -gt "$2" ]; then echo "managed node $1 did not exit" >&2; exit 1; fi
		sleep .1
	done
	if wait "$1"; then
		echo "managed node $1 exited with status 0" >&2
		exit 1
	fi
}

wait_tunnel() {
	i=0
	until ping -q -W 1 -c 1 10.10.0.2 >/dev/null; do
		i=$((i + 1))
		if [ "$i" -ge 8 ]; then echo 'no tunnel response' >&2; exit 1; fi
	done
}

check_traffic() {
	ping -q -w 3 -i .2 -c 3 -M do -s 1220 10.10.0.2
	ip netns exec other ping -q -w 3 -i .2 -c 3 10.10.0.1
}

check_unauth() {
	# An unauthorised source must not cross the tunnel even with a valid route back.
	ip -n other addr add 10.10.0.3/32 dev sr0
	ip route add 10.10.0.3/32 dev sr0
	if ip netns exec other ping -q -I 10.10.0.3 -c 1 -W 1 10.10.0.1 >/dev/null; then
		echo 'unexpected reply for unpinned address' >&2
		exit 1
	fi
}

road() {
	(cd /run/road && "$bin" road "$@")
}

issue_map() {
	road map "$1" "$2" > "$3.new"
	mv "$3.new" "$3"
}

if [ "${MANAGED:-0}" = 1 ]; then
	if [ "${KERNEL_PEER:-0}" = 1 ] || [ "${KERNEL_DIAL:-0}" = 1 ]; then
		echo 'MANAGED=1 is incompatible with KERNEL_PEER/KERNEL_DIAL' >&2
		exit 1
	fi
	mkdir /run/road
	road init 42
	road invite 0 > /run/road/inv0
	road invite 1 > /run/road/inv1
	road enroll 0 "$a" 192.0.2.1:51820 < /run/road/inv0
	road enroll 1 "$b" 192.0.2.2:51820 < /run/road/inv1
	if road map 0 5 >/dev/null 2>&1; then
		echo 'unexpected map before approval and grant' >&2
		exit 1
	fi
	road approve 0 "$a"
	road approve 1 "$b"
	road grant 0
	road grant 1
	ver=$(road version)

	issue_map 0 90 /run/road/old.map
	issue_map 0 10 /run/road/slot0.map
	issue_map 1 10 /run/road/slot1.map
	init_end=$(($(date +%s) + 10))

	# Slot 0 listens on 10.10.0.1; slot 1 dials from 10.10.0.2.
	"$bin" managed sr0 192.0.2.1:51820 42 "$ver" /run/road/slot0.map < /run/a.key 2>/run/slot0.err &
	client=$!
	wait_link
	ip addr add 10.10.0.1 peer 10.10.0.2 dev sr0
	ip link set sr0 up
	ip link show sr0 | grep -q 'mtu 1248'

	ip netns exec other "$bin" managed sr0 192.0.2.2:51820 42 "$ver" /run/road/slot1.map < /run/b.key 2>/run/slot1.err &
	server=$!
	wait_link -n other
	ip -n other addr add 10.10.0.2 peer 10.10.0.1 dev sr0
	ip -n other link set sr0 up
	ip -n other link show sr0 | grep -q 'mtu 1248'

	# Live renewal across a Road version bump before the initial TTL lapses.
	road revoke 1
	if road map 1 10 >/dev/null 2>&1; then
		echo 'unexpected map while grant revoked' >&2
		exit 1
	fi
	road grant 1
	ver2=$(road version)
	test "$ver2" -gt "$ver"
	issue_map 0 30 /run/road/slot0.map
	issue_map 1 15 /run/road/slot1.map

	wait_tunnel
	check_unauth

	# Confirm both peers stay live and pass traffic strictly past the initial TTL.
	while [ "$(date +%s)" -le "$init_end" ]; do
		sleep .1
	done
	is_running "$client"
	is_running "$server"
	check_traffic

	# Revoke slot 1 and let its renewed map expire naturally.
	road revoke 1
	if road map 1 10 >/dev/null 2>&1; then
		echo 'unexpected map after revoke 1' >&2
		exit 1
	fi
	wait_exit "$server" 160
	server=
	grep -q 'Road map expired, withdrawn or changed' /run/slot1.err
	wait_no_link -n other
	if ping -q -c 1 -W 1 10.10.0.2 >/dev/null; then
		echo 'unexpected reply after slot 1 map expiry' >&2
		exit 1
	fi
	is_running "$client"

	if timeout 2 "$bin" managed sr0 invalid-bind 42 "$ver2" /run/road/slot1.map < /run/b.key 2>/run/restart.err; then
		echo 'expired map accepted at restart' >&2
		exit 1
	fi
	grep -qx 'invalid, stale or unauthorized Road map' /run/restart.err

	# A still-unexpired older version must not roll back a live lease.
	mv /run/road/old.map /run/road/slot0.map
	wait_exit "$client" 30
	client=
	grep -q 'Road map expired, withdrawn or changed' /run/slot0.err
	wait_no_link

	issue_map 0 30 /run/road/slot0.map
	"$bin" managed sr0 192.0.2.1:51820 42 "$ver2" /run/road/slot0.map < /run/a.key 2>/run/slot0.err &
	client=$!
	wait_link
	# Withdraw the restarted listener's map well before expiry.
	road revoke 0
	if road map 0 10 >/dev/null 2>&1; then
		echo 'unexpected map after revoke 0' >&2
		exit 1
	fi
	rm -f /run/road/slot0.map
	wait_exit "$client" 30
	client=
	grep -q 'Road map expired, withdrawn or changed' /run/slot0.err
	wait_no_link
	exit 0
fi

role=dial
if [ "${KERNEL_PEER:-0}" = 1 ]; then
	test "$(wg pubkey < /run/a.key)" = "$a"
	ip -n other link add sr0 type wireguard
	ip netns exec other wg set sr0 listen-port 51820 private-key /run/b.key peer "$a" allowed-ips 10.10.0.1/32
	if [ "${KERNEL_DIAL:-0}" = 1 ]; then role=listen; fi
else
	ip netns exec other "$bin" listen sr0 192.0.2.2:51820 192.0.2.1:51820 10.10.0.2 10.10.0.1 "$a" < /run/b.key &
	server=$!
fi
wait_link -n other
ip -n other addr add 10.10.0.2 peer 10.10.0.1 dev sr0
if [ "${KERNEL_PEER:-0}" = 1 ]; then ip -n other link set sr0 mtu 1248; fi
ip -n other link set sr0 up
"$bin" "$role" sr0 192.0.2.1:51820 192.0.2.2:51820 10.10.0.1 10.10.0.2 "$b" < /run/a.key &
client=$!
wait_link
ip addr add 10.10.0.1 peer 10.10.0.2 dev sr0
ip link set sr0 up
ip link show sr0 | grep -q 'mtu 1248'
if [ "$role" = listen ]; then
	ip netns exec other wg set sr0 peer "$a" endpoint 192.0.2.1:51820 persistent-keepalive 25
fi
wait_tunnel
check_traffic
check_unauth
ISOLATED
