#!/bin/sh
# Three-node mesh + separate Road hub integration test in isolated namespaces.
# Exercises remote enrollment, source NAT and stale enrolled endpoints (forcing
# hub-observed endpoints), full MTU-1200 pings across all pairs, direct-path
# block -> hub relay fallback -> direct restore -> hub block (<20s) to
# prove direct upgrade, and live pair revocation (5s map refresh).
exec unshare -Urnm sh -eu <<'ISOLATED'
mount --make-rprivate /
mount -t tmpfs tmpfs /run
mkdir /run/netns

ip link add br0 type bridge
ip link set br0 up

add_ns() {
	ns=$1
	addr=$2
	ip netns add "$ns"
	ip link add "veth-$ns" type veth peer name eth0 netns "$ns"
	ip link set "veth-$ns" master br0
	ip link set "veth-$ns" up
	ip -n "$ns" link set lo up
	ip -n "$ns" addr add "$addr/24" dev eth0
	ip -n "$ns" link set eth0 up
}

add_ns hub 192.0.2.1
add_ns n0 192.0.2.10
add_ns n1 192.0.2.11
add_ns n2 192.0.2.12

bin=$PWD/build/silphroad
umask 077
"$bin" genkey > /run/hub.key
"$bin" genkey > /run/n0.key
"$bin" genkey > /run/n1.key
"$bin" genkey > /run/n2.key
hub_pub=$("$bin" pubkey < /run/hub.key)
pub0=$("$bin" pubkey < /run/n0.key)
pub1=$("$bin" pubkey < /run/n1.key)
pub2=$("$bin" pubkey < /run/n2.key)

cleanup() {
	rc=$?
	for pid in "${n0_pid:-}" "${n1_pid:-}" "${n2_pid:-}" "${hub_pid:-}"; do
		if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || :; fi
	done
	wait 2>/dev/null || :
	if [ "$rc" -ne 0 ]; then
		for log in /run/hub.err /run/n0.err /run/n1.err /run/n2.err; do
			if [ -s "$log" ]; then
				echo "=== $log ===" >&2
				cat "$log" >&2 || :
			fi
		done
	fi
}
trap cleanup EXIT

is_running() {
	kill -0 "$1" 2>/dev/null
}

check_alive() {
	for spec in "hub:${hub_pid:-}" "n0:${n0_pid:-}" "n1:${n1_pid:-}" "n2:${n2_pid:-}"; do
		name=${spec%:*}
		pid=${spec#*:}
		if [ -z "$pid" ] || ! is_running "$pid"; then
			echo "$name exited unexpectedly" >&2
			exit 1
		fi
	done
}

wait_hub() {
	i=0
	until ip netns exec hub ss -Hlun 'sport = :51800' | grep -q ':51800'; do
		if ! is_running "$hub_pid"; then
			echo 'hub exited before binding UDP socket' >&2
			exit 1
		fi
		i=$((i + 1))
		if [ "$i" -gt 100 ]; then
			echo 'hub UDP socket did not bind' >&2
			exit 1
		fi
		sleep .02
	done
}

wait_link() {
	ns=$1
	pid=$2
	i=0
	until ip -n "$ns" link show dev sr0 >/dev/null 2>&1; do
		if ! is_running "$pid"; then
			echo "mesh node $ns exited before creating sr0" >&2
			exit 1
		fi
		i=$((i + 1))
		if [ "$i" -gt 100 ]; then
			echo "TUN sr0 did not appear in $ns" >&2
			exit 1
		fi
		sleep .02
	done
}

configure_tun() {
	ns=$1
	slot=$2
	ip -n "$ns" addr add "10.10.0.$((slot + 1))/24" dev sr0
	ip -n "$ns" link set sr0 up
	ip -n "$ns" link show sr0 | grep -q 'mtu 1200'
}

wait_mesh() {
	deadline=$(($(date +%s) + $1))
	while :; do
		check_alive
		if ip netns exec n0 ping -q -W 1 -c 1 10.10.0.2 >/dev/null 2>&1 &&
		   ip netns exec n0 ping -q -W 1 -c 1 10.10.0.3 >/dev/null 2>&1 &&
		   ip netns exec n1 ping -q -W 1 -c 1 10.10.0.3 >/dev/null 2>&1; then
			return 0
		fi
		if [ "$(date +%s)" -ge "$deadline" ]; then
			echo "mesh did not converge within ${1}s" >&2
			exit 1
		fi
		sleep .2
	done
}

# MTU 1200 minus 20-byte IPv4 header and 8-byte ICMP header = 1172-byte payload.
check_pair() {
	ip netns exec "$1" ping -q -w 3 -i .2 -c 3 -M do -s 1172 "$2" >/dev/null
}

check_full_mesh() {
	check_pair n0 10.10.0.2
	check_pair n1 10.10.0.1
	check_pair n0 10.10.0.3
	check_pair n2 10.10.0.1
	check_pair n1 10.10.0.3
	check_pair n2 10.10.0.2
}

# Filter on input hooks only so local sendto() never sees EPERM.
block_direct() {
	for ns in n0 n1 n2; do
		ip netns exec "$ns" nft -f - <<'NFT'
table ip mesh_direct {
	chain input {
		type filter hook input priority 0; policy accept;
		iifname "eth0" ip saddr { 192.0.2.10, 192.0.2.11, 192.0.2.12 } drop
	}
}
NFT
	done
}

unblock_direct() {
	for ns in n0 n1 n2; do
		ip netns exec "$ns" nft delete table ip mesh_direct
	done
}

block_hub() {
	ip netns exec hub nft -f - <<'NFT'
table ip mesh_hub {
	chain input {
		type filter hook input priority 0; policy accept;
		iifname "eth0" drop
	}
}
NFT
	for ns in n0 n1 n2; do
		ip netns exec "$ns" nft -f - <<'NFT'
table ip mesh_hub {
	chain input {
		type filter hook input priority 0; policy accept;
		iifname "eth0" ip saddr 192.0.2.1 drop
	}
}
NFT
	done
}

unblock_hub() {
	ip netns exec hub nft delete table ip mesh_hub
	for ns in n0 n1 n2; do
		ip netns exec "$ns" nft delete table ip mesh_hub
	done
}

wait_pair_down() {
	deadline=$(($(date +%s) + $1))
	while :; do
		check_alive
		if ! ip netns exec n0 ping -q -W 1 -c 1 10.10.0.2 >/dev/null 2>&1 &&
		   ! ip netns exec n1 ping -q -W 1 -c 1 10.10.0.1 >/dev/null 2>&1; then
			return 0
		fi
		if [ "$(date +%s)" -ge "$deadline" ]; then
			echo "revoked pair (0, 1) still passing traffic after ${1}s" >&2
			exit 1
		fi
		sleep .5
	done
}

road() {
	(cd /run/road && "$bin" road "$@")
}

# Deliberately stale endpoints: direct paths require hub observations.
mkdir /run/road
road init 42
road invite 0 > /run/road/inv0
road invite 1 > /run/road/inv1
road invite 2 > /run/road/inv2
road enroll 0 "$pub0" 192.0.2.200:40000 < /run/road/inv0
road enroll 1 "$pub1" 192.0.2.201:40001 < /run/road/inv1
(cd /run/road && exec ip netns exec hub "$bin" hub '[::]:51800' --tcp-listen 192.0.2.1:443 < /run/hub.key 2>/run/hub.err) &
hub_pid=$!
wait_hub
[ "$(ip netns exec hub "$bin" hub-key '[::1]:51800')" = "$hub_pub" ]

join_node() {
	ip netns exec n2 "$bin" join 192.0.2.12:0 192.0.2.1:51800 "$hub_pub" "$1" 2 /run/road/inv2 < /run/n2.key
}
before=$(road version)
if join_node 43 2>/run/wrong-road; then exit 1; fi
grep -q 'request denied' /run/wrong-road
test "$(road version)" = "$before"
join_node 42
if join_node 42 2>/run/reused; then exit 1; fi
grep -q 'invitation invalid or already used' /run/reused
test "$(road version)" = "$((before + 1))"
road approve 0 "$pub0"
road approve 1 "$pub1"
road approve 2 "$pub2"
road grant 0 1
road grant 1 0
road grant 0 2
road grant 2 0
road grant 1 2
road grant 2 1
ver=$(road version)

# Translate the same socket for hub and direct traffic. Unsolicited inbound
# datagrams cannot reach the socket before it punches an outbound path.
ip netns exec n2 nft -f - <<'NFT'
table ip nat_test {
	chain post {
		type nat hook postrouting priority srcnat;
		udp sport 51822 snat to 192.0.2.12:41022
	}
	chain input {
		type filter hook input priority filter;
		iifname "eth0" udp dport { 41022, 51822 } ct state new drop
	}
}
NFT

# Start three mesh nodes in isolated namespaces.
mkdir /run/silphroad-client
ip netns exec n0 "$bin" mesh-service 192.0.2.1:51800 "$hub_pub" 42 "$ver" 0 --tcp-hub 192.0.2.1:443 < /run/n0.key 2>/run/n0.err &
n0_pid=$!

ip netns exec n1 "$bin" mesh sr0 192.0.2.11:51821 192.0.2.1:51800 "$hub_pub" 42 "$ver" 1 0 2 < /run/n1.key 2>/run/n1.err &
n1_pid=$!
wait_link n1 "$n1_pid"
configure_tun n1 1

ip netns exec n2 "$bin" mesh sr0 192.0.2.12:51822 192.0.2.1:51800 "$hub_pub" 42 "$ver" 2 0 1 < /run/n2.key 2>/run/n2.err &
n2_pid=$!
wait_link n2 "$n2_pid"
configure_tun n2 2

# 1. Full mesh convergence and MTU-1200 full-size pings across all pairs.
wait_mesh 15
check_full_mesh
check_alive

# Count every connection attempt, including switches shorter than a report cycle.
idle_udp() {
	ip netns exec n0 nft -f - <<'NFT'
table ip idle {
	chain output {
		type filter hook output priority 0; policy accept;
		ip daddr 192.0.2.1 tcp dport 443 tcp flags syn counter
	}
}
NFT
	sleep 11
	check_alive
	ip netns exec n0 nft list chain ip idle output | grep -q 'counter packets 0 bytes 0'
	ip netns exec n0 nft delete table ip idle
}

check_path() {
	python3 - "$bin" "$1" "$2" <<'PY'
import json, subprocess, sys, time
binary, path, transport = sys.argv[1:]
for args in [('status', '--json'), ('events', '--json', '--once')]:
    deadline = time.monotonic() + 10
    while True:
        report = json.loads(subprocess.check_output([binary, *args]))
        peer = next((p for p in report['peers'] if p['slot'] == 1), None)
        if peer and peer['path'] == path and report['hub_transport'] == transport:
            break
        assert time.monotonic() < deadline, report
        time.sleep(.2)
    assert report['api_version'] == 1 and report['hub_connected'], report
    assert peer['direct_rtt_ms'] >= 0 and peer['direct_rtt_age_ms'] >= 0, peer
    assert peer['path_change_age_ms'] >= 0 and peer['path_change_reason'], peer
    if path == 'direct':
        assert peer['rtt_ms'] == peer['direct_rtt_ms'] and peer['jitter_ms'] >= 0, peer
        assert peer['rtt_age_ms'] == peer['direct_rtt_age_ms'], peer
    else:
        assert peer['relay_transport'] == transport, peer
        assert all(peer[k] is None for k in ('rtt_ms', 'jitter_ms', 'rtt_age_ms')), peer
PY
}

idle_udp
check_path direct udp

# Keep active traffic flowing through the first direct miss, without a 100ms
# poll quantization or a second-miss blackhole.
ip netns exec n0 ping -D -i .02 -w 4 10.10.0.2 > /run/failover.ping 2>&1 &
failover_pid=$!
sleep .5
block_direct
wait "$failover_pid" || :
python3 - <<'PY'
import re
text = open('/run/failover.ping').read()
seq = [int(n) for n in re.findall(r'icmp_seq=(\d+)', text)]
assert len(seq) >= 100 and max(b - a for a, b in zip(seq, seq[1:])) <= 12, text
PY
check_path relay udp
unblock_direct
wait_mesh 15
check_path direct udp

# Block only n0's UDP control traffic and all direct peer traffic. n0 must
# authenticate and relay through TCP, then migrate back when UDP is restored.
block_direct
ip netns exec n0 nft -f - <<'NFT'
table ip mesh_udp_hub {
	chain input { type filter hook input priority 0; policy accept; iifname "eth0" ip saddr 192.0.2.1 udp sport 51800 drop; }
}
NFT
for _ in $(seq 1 75); do
	if ip netns exec hub ss -Htn 'sport = :443' | grep -q '192.0.2.1:443'; then break; fi
	sleep .2
done
if ! ip netns exec hub ss -Htn 'sport = :443' | grep -q '192.0.2.1:443'; then
	ip netns exec hub ss -Htan >&2
	ip netns exec n0 ss -Htan >&2
	cat /run/n0.err >&2
	cat /run/hub.err >&2
	echo 'TCP fallback connection not observed' >&2
	exit 1
fi
wait_mesh 15
check_full_mesh
check_path relay tcp
ip netns exec n0 nft delete table ip mesh_udp_hub
for _ in $(seq 1 75); do
	if ! ip netns exec hub ss -Htn 'sport = :443' | grep -q '192.0.2.1:443'; then break; fi
	sleep .2
done
if ip netns exec hub ss -Htn 'sport = :443' | grep -q '192.0.2.1:443'; then
	echo 'TCP relay did not migrate back to UDP' >&2
	exit 1
fi
check_path relay udp
idle_udp
unblock_direct
wait_mesh 15

# 2. Block direct peer-to-peer UDP; nodes must fall back to hub relay
# and carry full-size MTU-1200 packets through the double-encapsulated relay.
block_direct
wait_mesh 15
check_full_mesh
check_alive

# 3. Restore direct connectivity, allow direct probes and a 5s map refresh
# while the hub is still reachable, then blackhole the hub for <20s to prove
# all pairs upgraded back to direct paths using hub-observed endpoints.
unblock_direct
for _ in 1 2 3; do
	sleep 2
	ip netns exec n0 ping -q -W 1 -c 1 10.10.0.2 >/dev/null 2>&1 || :
	ip netns exec n0 ping -q -W 1 -c 1 10.10.0.3 >/dev/null 2>&1 || :
	ip netns exec n1 ping -q -W 1 -c 1 10.10.0.3 >/dev/null 2>&1 || :
done
check_alive

block_hub
hub_blocked_at=$(date +%s)
wait_mesh 8
check_full_mesh
hub_block_secs=$(($(date +%s) - hub_blocked_at))
unblock_hub
if [ "$hub_block_secs" -ge 20 ]; then
	echo "hub was blocked for ${hub_block_secs}s (expected < 20s)" >&2
	exit 1
fi
check_alive

# 4. Revoke pair (0, 1) live; map refresh every 5s must isolate (0, 1) while
# keeping (0, 2), (1, 2), and all node/hub processes alive.
road revoke 0 1
road revoke 1 0
if road map 0 10 1 >/dev/null 2>&1 || road map 1 10 0 >/dev/null 2>&1; then
	echo 'unexpected map after live pair revoke' >&2
	exit 1
fi
wait_pair_down 15
check_pair n0 10.10.0.3
check_pair n2 10.10.0.1
check_pair n1 10.10.0.3
check_pair n2 10.10.0.2
if ip netns exec n0 ping -q -W 1 -c 1 10.10.0.2 >/dev/null 2>&1 ||
   ip netns exec n1 ping -q -W 1 -c 1 10.10.0.1 >/dev/null 2>&1; then
	echo 'revoked pair (0, 1) unexpectedly resumed traffic' >&2
	exit 1
fi
check_alive

# Direct traffic must also stop when no authenticated renewals arrive.
block_hub
sleep 31
if ip netns exec n0 ping -q -W 1 -c 1 10.10.0.3 >/dev/null; then
	echo 'direct path survived lease expiry' >&2
	exit 1
fi
unblock_hub
road grant 0 1
road grant 1 0
wait_mesh 25
check_full_mesh
check_alive
echo 'PASS: remote enrollment, IPv6 hub, TCP fallback/migration, three-node mesh, NAT, relay fallback, direct upgrade, revocation and outage recovery'
ISOLATED
