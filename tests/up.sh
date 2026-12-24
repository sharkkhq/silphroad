#!/bin/bash
set -euo pipefail
exec unshare ${OPERATOR:+--map-auto} -Urnmupf --mount-proc --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
bin=$PWD/build/silphroad
api=$PWD/build/dashboard
for dir in /run /var/lib /opt /etc/systemd/system; do mount -t tmpfs tmpfs "$dir"; done
cd /opt
hostname workstation
ip link set lo up
ip netns add laptop
ip link add host0 type veth peer name node0 netns laptop
ip addr add 192.0.2.1/24 dev host0
ip link set host0 up
ip -n laptop addr add 192.0.2.2/24 dev node0
ip -n laptop link set node0 up
ip -n laptop link set lo up
echo '192.0.2.1 jumpgate' > hosts
mount --bind /opt/hosts /etc/hosts
getent ahostsv4 jumpgate >/dev/null
# Exercise the generated unit's actual ExecStart separately, without a host service manager.
cat > systemctl <<'EOF'
#!/bin/sh
case $1 in
    list-units|daemon-reload) exit 0;;
    enable)
        if [ "$2 $3" = '--now silphroad-control.socket' ]; then exit 0; fi
        if [ "$2" = silphroad-client.service ] || [ "$2 $3" = '--now silphroad-client.service' ]; then touch /run/enabled; exit 0; fi
        exit 1;;
    restart)
        test "$2" = silphroad-client.service && touch /run/restarted;;
    disable) test "$2 $3" = '--now silphroad-client.service' && rm -f /run/enabled;;
    is-active) test -e /run/enabled;;
    *) exit 1;;
esac
EOF
chmod +x systemctl
mount --bind /opt/systemctl /usr/bin/systemctl
reject() { if "$@" >/dev/null 2>&1; then echo "unexpected success: $1 $2" >&2; exit 1; fi; }
wait_for() {
    for i in {1..240}; do if "$@"; then return; fi; sleep .1; done
    echo "timeout waiting for $*" >&2
    exit 1
}
trap 'jobs -pr | xargs -r kill' EXIT
"$bin" road init 42 all
"$bin" genkey > hub.key
pub=$("$bin" pubkey < hub.key)
hub=192.0.2.1:51800
"$bin" hub 0.0.0.0:51800 < hub.key &
"$bin" genkey > admin.key
"$api" https://example.com "$hub" "$pub" < admin.key > listen &
wait_for grep -q Listening listen
csrf=$(curl -qfsS -D login.hdr -H 'Content-Type: application/json' -d "{\"username\":\"admin\",\"password\":\"$(cat admin.key)\"}" http://127.0.0.1:8080/api/login | sed -n 's/.*"csrf":"\([^"]*\)".*/\1/p')
cookie=$(sed -n 's/^Set-Cookie: \([^;]*\);.*/\1/p' login.hdr | tr -d '\r')
request() {
    local op=$1; shift
    curl -qfsS -H "Cookie: $cookie" -H "X-CSRF-Token: $csrf" "http://127.0.0.1:8080/api/$op" "$@"
}
key=/var/lib/silphroad/node.key
unit=/etc/systemd/system/silphroad-client.service
client_cmd() { "$bin" "$@"; }
if [ -n "${OPERATOR-}" ]; then
    mount -t tmpfs tmpfs /usr/local/bin
    "$bin" install nobody
    socket_unit=/etc/systemd/system/silphroad-control.socket
    sock=$(sed -n 's/^ListenStream=//p' "$socket_unit")
    operator=$(sed -n 's/^SocketUser=//p' "$socket_unit")
    handler=$(sed -n 's/^ExecStart=//p' /etc/systemd/system/silphroad-control@.service)
    systemd-socket-activate --accept --inetd -l "$sock" $handler 2>socket.log &
    wait_for test -S "$sock"
    chown "$operator" "$sock"
    chmod 600 "$sock"
    client_cmd() { setpriv --reuid="$operator" /usr/local/bin/silphroad "$@"; }
    client_cmd status | grep -q 'Not registered'
    reject setpriv --reuid=1001 /usr/local/bin/silphroad status
    chmod 666 "$sock"
    reject setpriv --reuid=1001 /usr/local/bin/silphroad status
    chmod 600 "$sock"
    reject client_cmd install
    reject client_cmd up $'jumpgate\nlogout'
fi
reject client_cmd reup
reject client_cmd reup jumpgate
reject client_cmd up jumpgate <<<no
test ! -e "$key"
if [ -n "${OPERATOR-}" ]; then
    setpriv --reuid="$operator" /usr/local/bin/silphroad up jumpgate <<<yes > pending &
    pending=$!
    wait_for grep -q 'Waiting for' pending
    reject client_cmd down
    reject client_cmd reup
    kill "$pending"
    wait "$pending" || test $? = 143
    wait_for flock -n /var/lib/silphroad true
    test ! -e "$unit"
    reject client_cmd reup
fi
client_cmd up jumpgate <<<yes > log &
up=$!
wait_for grep -q 'Waiting for' log
test ! -e "$unit"
test "$(stat -c %a "$key")" = 600
node=$("$bin" pubkey < "$key")
mkdir /opt/elsewhere
(cd /opt/elsewhere && "$bin" devices) | grep -F workstation | grep -F 'Pending approval' | grep -Fq "$node"
reject "$bin" approve workstation <<<no
"$bin" genkey > second.key
second=$("$bin" pubkey < second.key)
reject "$bin" request "$hub" "$pub" workstation < second.key
reject "$bin" request "$hub" "$pub" 'bad name' < second.key
test "$("$bin" request "$hub" "$pub" workstation < "$key")" = '0 42 2 0'
test "$("$bin" request "$hub" "$pub" laptop < second.key)" = '0 42 3 1'
request road | grep -Fq '"name":"laptop"'
request approve --json "{\"slot\":1,\"public_key\":\"$second\"}" >/dev/null
reject "$bin" road map 1 30 0
reject "$bin" --dir /opt/elsewhere approve workstation <<<yes
mkdir /opt/other
(cd /opt/other && "$bin" road init 43 all && exec "$bin" hub 127.0.0.1:51801 < /opt/hub.key) &
other=$!
wait_for test -e /opt/other/.presence
(cd /opt/elsewhere && ! "$bin" devices 2>error && grep -q 'multiple hubs' error)
(cd /opt/elsewhere && "$bin" --dir /opt devices) | grep -q workstation
"$bin" devices | grep -q workstation
kill "$other"
wait "$other" || test $? = 143
(cd /opt/elsewhere && "$bin" approve workstation <<<yes)
wait "$up"
"$bin" road map 0 30 1 >/dev/null
"$bin" road map 1 30 0 >/dev/null
systemd-analyze verify "$unit"
mkdir -m700 /run/silphroad-client
start=$(sed -n 's/^ExecStart=//p' "$unit")
ip netns exec laptop "$bin" client 192.0.2.1:51800 "$pub" 42 5 1 0 < second.key &
connected() { "$bin" status 2>/dev/null | grep -q 'Hub: Connected'; }
peer_ready() { client_cmd status | grep -Fq 10.10.0.2; }
no_peer() { connected && ! peer_ready; }
seen() { "$bin" devices | grep -q 'workstation.*Connected'; }
for attempt in 1 2; do
    (cd /run/silphroad-client && exec $start) &
    client=$!
    wait_for connected
    wait_for seen
    wait_for ping -c1 -W1 -q 10.10.0.2 >/dev/null
    wait_for peer_ready
    if [ "$attempt" = 1 ]; then
        # Count only 16-byte encrypted control requests, not relay traffic.
        nft add table ip silph_test
        nft 'add chain ip silph_test out { type filter hook output priority 0; }'
        nft add rule ip silph_test out udp dport 51800 udp length 58 counter
        sleep 6
        polls=$(nft list chain ip silph_test out | awk '/counter packets/ {print $(NF-2)}')
        [[ $polls = 1 || $polls = 2 ]]
    else
        "$bin" road revoke 0 1
        wait_for no_peer
        reject ping -c1 -W1 10.10.0.2
    fi
    kill "$client"
    wait "$client" || test $? = 143
    if [ "$attempt" = 1 ]; then
        # Local restart refreshes a stale installed binary and restarts without hub contact.
        reject client_cmd reup jumpgate
        printf 'stale' > /var/lib/silphroad/silphroad
        chmod 700 /var/lib/silphroad/silphroad
        rm -f /run/restarted
        client_cmd reup | grep -q 'Client restarted (10.10.0.1)'
        test -e /run/enabled && test -e /run/restarted
        cmp -s "$bin" /var/lib/silphroad/silphroad
        test "$("$bin" pubkey < "$key")" = "$node"
    fi
    client_cmd down
    rm -f /run/silphroad-client/.presence
    test ! -e /run/enabled
    client_cmd status | grep -q Disconnected
    reject client_cmd up 127.0.0.1
    if [ "$attempt" = 1 ]; then
        rm -f /run/restarted
        client_cmd reup | grep -q 'Client restarted (10.10.0.1)'
        test -e /run/enabled && test -e /run/restarted
        client_cmd down
        client_cmd up
    fi
    test "$("$bin" pubkey < "$key")" = "$node"
done
(cd /opt/elsewhere && "$bin" remove workstation)
reject "$bin" lookup "$hub" "$pub" workstation < "$key"
reject "$bin" up
reject "$bin" road map 1 30 0
# reup is strictly local: it still restarts from local state even when hub rejects/is unreachable.
rm -f /run/restarted
client_cmd reup | grep -q 'Client restarted (10.10.0.1)'
test -e /run/enabled && test -e /run/restarted
client_cmd logout
reject client_cmd reup
test ! -e "$key" && test ! -e "$unit"
"$bin" status | grep -q 'Not registered'
# Only successful new reservations count against the per-source creation budget.
for n in 3 4 5; do
    "$bin" genkey > next.key
    if [ "$n" = 5 ]; then reject "$bin" request "$hub" "$pub" "node$n" < next.key
    else "$bin" request "$hub" "$pub" "node$n" < next.key >/dev/null; fi
done
echo 'PASS: pin, pending registration, approval, automatic grants, live peers, reconnect, removal and throttling'
ISOLATED
)"
