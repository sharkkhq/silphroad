#!/bin/sh
# Real two-peer TCP survives managed daemon restarts without replacing the TUN.
exec unshare -Urnm sh -eu <<'ISOLATED'
mount --make-rprivate /
mount -t tmpfs tmpfs /run
mkdir /run/netns /run/road /run/silphroad-client
ip link add br0 type bridge
ip link set br0 up
for spec in 'hub 1' 'n0 10' 'n1 11'; do
    set -- $spec
    ns=$1 addr=$2
    ip netns add "$ns"
    ip link add "veth-$ns" type veth peer name eth0 netns "$ns"
    ip link set "veth-$ns" master br0
    ip link set "veth-$ns" up
    ip -n "$ns" link set lo up
    ip -n "$ns" addr add "192.0.2.$addr/24" dev eth0
    ip -n "$ns" link set eth0 up
done
# Exercise allocation beyond sr0 and rediscovery without local.info.
ip -n n0 link add sr0 type dummy
bin=$PWD/build/silphroad
umask 077
for name in hub n0 n1; do "$bin" genkey > "/run/$name.key"; done
hub_pub=$("$bin" pubkey < /run/hub.key)
pub0=$("$bin" pubkey < /run/n0.key)
pub1=$("$bin" pubkey < /run/n1.key)
road() { (cd /run/road && "$bin" road "$@"); }
road init 42

cleanup() {
    rc=$?
    for pid in "${hub_pid:-}" "${n0_pid:-}" "${n1_pid:-}" "${server_pid:-}" "${tcp_pid:-}"; do
        if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || :; fi
    done
    wait 2>/dev/null || :
    if [ "$rc" -ne 0 ]; then
        for log in /run/hub.err /run/n0.err /run/n1.err /run/server.err /run/tcp.err; do
            if [ -s "$log" ]; then echo "=== $log ===" >&2; cat "$log" >&2; fi
        done
    fi
}
trap cleanup EXIT
wait_for() {
    i=0
    until "$@"; do
        i=$((i + 1))
        if [ "$i" -gt 600 ]; then echo "timeout: $*" >&2; exit 1; fi
        sleep .1
    done
}
alive() { kill -0 "$1" 2>/dev/null; }
start_n0() {
    ip netns exec n0 "$bin" mesh-service "$@" 192.0.2.1:51800 "$hub_pub" 42 "$ver" 0 < /run/n0.key 2>>/run/n0.err &
    n0_pid=$!
}
stop_n0() {
    kill "$n0_pid"
    wait "$n0_pid" || [ "$?" -eq 143 ]
    n0_pid=
}
index() { ip -n n0 -o link show dev sr1 | sed -n 's/^\([0-9]*\):.*/\1/p'; }
mtu() { ip -n n0 -o link show dev sr1 | sed -n 's/.*mtu \([0-9]*\).*/\1/p'; }
configured() {
    ip -n n0 -4 addr show dev sr1 2>/dev/null | grep -q '10\.10\.0\.1/24' &&
    ip -n n0 -4 route show exact 10.10.0.0/24 | grep -q 'dev sr1 .*src 10\.10\.0\.1'
}
mesh_ready() {
    ip netns exec n0 ping -q -W 1 -c 1 10.10.0.2 >/dev/null 2>&1 &&
    ip netns exec n1 ping -q -W 1 -c 1 10.10.0.1 >/dev/null 2>&1
}
(cd /run/road && exec ip netns exec hub "$bin" hub 192.0.2.1:51800 < /run/hub.key 2>/run/hub.err) &
hub_pid=$!
wait_for sh -c 'ip netns exec hub ss -Hlun "sport = :51800" | grep -q :51800'
for slot in 0 1; do
    road invite "$slot" > "/run/inv$slot"
    eval "pub=\$pub$slot"
    ip netns exec "n$slot" "$bin" join "192.0.2.$((slot + 10)):0" 192.0.2.1:51800 "$hub_pub" 42 "$slot" "/run/inv$slot" < "/run/n$slot.key"
    road approve "$slot" "$pub"
done
road grant 0 1
road grant 1 0
ver=$(road version)
start_n0
ip netns exec n1 env SILPHROAD_IFACE=road0 "$bin" client 192.0.2.1:51800 "$hub_pub" 42 "$ver" 1 < /run/n1.key 2>/run/n1.err &
n1_pid=$!
wait_for configured
wait_for sh -c 'ip -n n1 link show dev road0 >/dev/null 2>&1'
wait_for mesh_ready
wait_for sh -c 'grep -q "0 42 sr1" /run/silphroad-client/local.info 2>/dev/null'
old_index=$(index)
old_mtu=$(mtu)
[ -n "$old_index" ]
[ -n "$old_mtu" ]

cat > /run/tcp.py <<'PY'
import os, socket, sys, time
mode = sys.argv[1]
if mode == 'server':
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(('10.10.0.2', 39000))
        listener.listen(1)
        open('/run/server.ready', 'w').close()
        conn, _ = listener.accept()
        with conn, conn.makefile('rb') as reader:
            conn.settimeout(60)
            for line in reader:
                conn.sendall(line)
else:
    with socket.create_connection(('10.10.0.2', 39000), 15) as sock:
        sock.settimeout(60)
        with sock.makefile('rb') as reader:
            after = 0
            for i in range(1000):
                post_restart = os.path.exists('/run/restarted2')
                line = ('packet-%d\n' % i).encode()
                sock.sendall(line)
                assert reader.readline() == line, 'TCP changed or reset at %d' % i
                if i == 2:
                    open('/run/tcp.ready', 'w').close()
                if post_restart:
                    after += 1
                if after == 3:
                    open('/run/tcp.done', 'w').close()
                    break
                time.sleep(.1)
            else:
                raise AssertionError('restart markers never arrived')
PY
ip netns exec n1 python3 /run/tcp.py server 2>/run/server.err &
server_pid=$!
wait_for test -f /run/server.ready
ip netns exec n0 python3 /run/tcp.py client 2>/run/tcp.err &
tcp_pid=$!
wait_for test -f /run/tcp.ready
alive "$tcp_pid"

for round in 1 2; do
    if [ "$round" -eq 2 ]; then rm -f /run/silphroad-client/local.info; fi
    stop_n0
    [ "$(index)" = "$old_index" ]
    [ "$(mtu)" = "$old_mtu" ]
    configured
    if ip -n n0 link show dev sr2 >/dev/null 2>&1; then echo 'unexpected sr2' >&2; exit 1; fi
    if [ "$round" -eq 1 ]; then start_n0 --persist-tun; else start_n0; fi
    wait_for configured
    wait_for sh -c 'grep -q "0 42 sr1" /run/silphroad-client/local.info 2>/dev/null'
    [ "$(index)" = "$old_index" ]
    [ "$(mtu)" = "$old_mtu" ]
    if ip -n n0 link show dev sr2 >/dev/null 2>&1; then echo 'restart allocated sr2' >&2; exit 1; fi
    alive "$tcp_pid"
    alive "$server_pid"
    touch "/run/restarted$round"
    if [ "$round" -eq 1 ]; then sleep 1; fi
done
# The same socket must carry data after both restarts, not merely reconnect.
wait_for test -f /run/tcp.done
wait "$tcp_pid"; tcp_pid=
wait "$server_pid"; server_pid=
stop_n0
configured
[ "$(index)" = "$old_index" ]
[ "$(mtu)" = "$old_mtu" ]
ip netns exec n0 "$bin" check-client 192.0.2.1:51800 "$hub_pub" 42 "$ver" 0 < /run/n0.key
[ "$(index)" = "$old_index" ]
[ "$(mtu)" = "$old_mtu" ]
configured
if ip netns exec n0 "$bin" tun-cleanup sr1 --slot 1 2>/dev/null; then echo 'wrong slot removed persistent TUN' >&2; exit 1; fi
ip netns exec n0 "$bin" tun-cleanup sr1 --slot 0
if ip -n n0 link show dev sr1 >/dev/null 2>&1; then echo 'persistent TUN survived cleanup' >&2; exit 1; fi
if ip -n n0 -4 route show exact 10.10.0.0/24 | grep -q 'dev sr1'; then echo 'route survived cleanup' >&2; exit 1; fi
ip -n n0 link show dev sr0 >/dev/null
kill "$n1_pid"
wait "$n1_pid" || [ "$?" -eq 143 ]
n1_pid=
ip -n n1 link show dev road0 >/dev/null
ip netns exec n1 env SILPHROAD_IFACE=road0 "$bin" client 192.0.2.1:51800 "$hub_pub" 42 "$ver" 1 --no-persist-tun < /run/n1.key 2>>/run/n1.err &
n1_pid=$!
wait_for sh -c 'ip netns exec n1 ss -Hlun | grep -q "\*:[0-9]"'
sleep .2
kill "$n1_pid"
wait "$n1_pid" || [ "$?" -eq 143 ]
n1_pid=
if ip -n n1 link show dev road0 >/dev/null 2>&1; then echo 'explicit opt-out left a persistent TUN' >&2; exit 1; fi
printf 'PASS: TCP survived two managed restarts; TUN ifindex %s, address and route stable; explicit cleanup removed sr1\n' "$old_index"
ISOLATED
