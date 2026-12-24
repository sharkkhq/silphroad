#!/bin/bash
set -euo pipefail
exec unshare -Urnmupf --mount-proc --propagation private bash -euo pipefail <<'ISOLATED'
bin=$PWD/build/silphroad
mount -t tmpfs tmpfs /run
cd /run
umask 077
mkdir owner netns
sr() { (cd "$1"; shift; exec "$bin" standalone "$@"); }
reject() { if "$@"; then echo "unexpected success: $*" >&2; exit 1; else test $? = 1; fi; }
owner=$(sr owner create)
reject sr owner create
test "$owner" = "$(sr owner owner)"
ip link add br0 type bridge
ip link set br0 up
for i in 1 2 3; do
    name=n$i
    mkdir "$name"
    ip netns add "$name"
    ip link add "v$i" type veth peer name eth0 netns "$name"
    ip link set "v$i" master br0 up
    ip -n "$name" addr add "192.0.2.$i/24" dev eth0
    ip -n "$name" link set eth0 up
    ip -n "$name" link set lo up
    key=$(sr "$name" request "$owner")
    test "$key" = "$(sr "$name" request "$owner")"
    test "$(stat -c %a "$name/device.key")" = 600
    reject sr "$name" request "$key"
    sr owner approve "$name" "192.0.2.$i:51820" "$key"
    reject sr owner approve other "192.0.2.4:51820" "$key"
    sr owner export "$name" > "$name/early"
done
sr owner devices | grep '10.10.0.3  n3 '
reject sr n1 import ../n2/early
for n in n1 n2 n3; do
    sr owner export "$n" > "$n/view"
    sr "$n" import view
    sr "$n" import view
done
reject sr n1 import early
cp n1/view n1/bad
printf '!' | dd of=n1/bad bs=1 seek=0 conv=notrunc status=none
reject sr n1 import bad
cmp n1/view n1/membership
cp n1/early n1/membership
reject sr n1 run 51820
rm n1/membership
reject sr n1 import early
sr n1 import view
declare -A pid
start() {
    (cd "$1"; exec ip netns exec "$1" "$bin" standalone run 51820) &
    pid[$1]=$!
}
stop() { kill "${pid[$1]}"; wait "${pid[$1]}" || test $? = 143; }
ping_peer() { ip netns exec "n$1" ping -c1 -W1 -M do -s1172 "10.10.0.$2" >/dev/null 2>&1; }
dns_peer() {
    ip netns exec "n$1" python3 - "$2" "$3" <<'PY'
import socket, sys
peer, expected = sys.argv[1:]
query = bytes.fromhex('123401000001000000000000') + b'\x02n' + peer.encode() + b'\x04road\0\0\1\0\1'
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
    sock.settimeout(2)
    sock.connect(('127.53.10.10', 53))
    sock.send(query)
    response = sock.recv(512)
    assert response[:2] == query[:2] and response[3] & 15 == int(expected)
    if expected == '0':
        assert response[-4:] == socket.inet_aton('10.10.0.' + peer)
PY
}
connected() {
    # A surviving dialer retries after 15 seconds of unanswered keepalives.
    for _ in {1..24}; do
        kill -0 "${pid[n$1]}" "${pid[n$2]}"
        if ping_peer "$1" "$2"; then return; fi
        sleep .1
    done
    echo "n$1 could not reach n$2" >&2; exit 1
}
for n in n1 n2 n3; do start "$n"; done
for pair in 12 13 21 23 31 32; do connected "${pair:0:1}" "${pair:1}"; done
reject sr n2 import view
for n in n1 n2 n3; do stop "$n"; done
ip netns del n1
start n2; start n3
connected 2 3; connected 3 2
dns_peer 2 3 0
# Cross the managed lease deadline without a hub or an owner.
sleep 31
ping_peer 2 3
ping_peer 3 2
stop n2
sr owner deny n2 n3
sr owner export n2 > n2/limited
sr n2 import limited
reject sr n2 import view
start n2
# The surviving dialer must still be denied across its retry window.
for _ in {1..17}; do reject ping_peer 3 2; done
kill -0 "${pid[n2]}" "${pid[n3]}"
dns_peer 2 3 3
stop n2
sr owner allow n2 n3
sr owner export n2 > n2/restored
sr n2 import restored
start n2
connected 2 3
sr owner remove n3
reject sr owner export n3
stop n2; stop n3
reject sr owner approve n3 192.0.2.3:51820 "$key"
mkdir replacement
replacement=$(sr replacement request "$owner")
sr owner approve n3 192.0.2.3:51820 "$replacement"
sr owner devices | grep '10.10.0.4  n3 '
sr owner export n3 > replacement/view
reject sr n3 import ../replacement/view
sr replacement import view
echo 'PASS: signed standalone mesh, offline restart, selective access and rollback rejection'
ISOLATED
