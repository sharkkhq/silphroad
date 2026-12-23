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

bin=./build/silphroad
umask 077
$bin genkey > /run/a.key
$bin genkey > /run/b.key
a=$($bin pubkey < /run/a.key)
b=$($bin pubkey < /run/b.key)
cleanup() {
	if [ -n "${client:-}" ]; then kill "$client" 2>/dev/null || :; fi
	if [ -n "${server:-}" ]; then kill "$server" 2>/dev/null || :; fi
	wait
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
i=0
until ping -q -W 1 -c 1 10.10.0.2 >/dev/null; do
	i=$((i + 1))
	if [ "$i" -ge 8 ]; then echo 'no tunnel response' >&2; exit 1; fi
done
ping -q -w 3 -i .2 -c 3 -M do -s 1220 10.10.0.2
ip netns exec other ping -q -w 3 -i .2 -c 3 10.10.0.1

# An unauthorised source must not cross the tunnel even with a valid route back.
ip -n other addr add 10.10.0.3/32 dev sr0
ip route add 10.10.0.3/32 dev sr0
if ip netns exec other ping -q -I 10.10.0.3 -c 1 -W 1 10.10.0.1 >/dev/null; then
	echo 'unexpected reply for unpinned address' >&2
	exit 1
fi
ISOLATED
