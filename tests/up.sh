#!/bin/bash
set -euo pipefail
exec unshare ${OPERATOR:+--map-auto} -Urnmupf --mount-proc --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
bin=$PWD/build/silphroad
api=$PWD/build/dashboard
mount -t tmpfs tmpfs /opt
mkdir -p /opt/etc-upper /opt/etc-work
mount -t overlay overlay -o lowerdir=/etc,upperdir=/opt/etc-upper,workdir=/opt/etc-work,userxattr /etc
mkdir -p /etc/silphroad /etc/ssh
for dir in /run /var/lib /etc/systemd/system /etc/silphroad /etc/ssh; do mount -t tmpfs tmpfs "$dir"; done
mkdir -p /etc/ssh/ssh_config.d /etc/ssh/sshd_config.d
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
if [ -n "${FIREWALL-}" ]; then
    iptables -P INPUT DROP
    iptables -A INPUT -i lo -j ACCEPT
    # Allow the test's outbound ping response without requiring xt_conntrack.
    iptables -A INPUT -p icmp --icmp-type echo-reply -j ACCEPT
    iptables -A INPUT -i host0 -j ACCEPT
    iptables -A INPUT -s 198.51.100.1/32 -j DROP
    iptables -N UNRELATED_CHAIN
    iptables -A UNRELATED_CHAIN -j RETURN
    iptables -A INPUT -s 198.51.100.2/32 -j UNRELATED_CHAIN
    iptables -S > /opt/iptables.before
    fw_unrelated_ok() {
        local rules
        rules=$(iptables -S)
        grep -Fxq -- '-P INPUT DROP' <<< "$rules"
        grep -Fxq -- '-A INPUT -i host0 -j ACCEPT' <<< "$rules"
        grep -Fxq -- '-A INPUT -s 198.51.100.1/32 -j DROP' <<< "$rules"
        grep -Fxq -- '-A INPUT -s 198.51.100.2/32 -j UNRELATED_CHAIN' <<< "$rules"
        grep -Fxq -- '-A UNRELATED_CHAIN -j RETURN' <<< "$rules"
    }
    fw_clean_ok() {
        iptables -S > /opt/iptables.after
        diff -u /opt/iptables.before /opt/iptables.after
    }
    write_fw_conf() {
        printf '%s' "$1" > /etc/silphroad/firewall.conf
        chown 0:0 /etc/silphroad/firewall.conf
        chmod 644 /etc/silphroad/firewall.conf
    }
    tcp_probe() {
        ip netns exec laptop python3 -c '
import socket, sys
with socket.create_connection(("10.10.0.1", int(sys.argv[1])), timeout=1.0) as s:
    s.settimeout(1.0)
    assert s.recv(16) == b"ok\n"
' "$1"
    }
    udp_probe() {
        ip netns exec laptop python3 -c '
import socket, sys
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
    s.settimeout(1.0)
    s.sendto(b"ping", ("10.10.0.1", int(sys.argv[1])))
    data, _ = s.recvfrom(64)
    assert data == b"pong"
' "$1"
    }
fi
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
        if [ -e /run/slow-restart ]; then sleep 0.6; fi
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
    client_cmd > overview.log
    grep -q 'Not registered' overview.log
    tty_cmd() { TERM=xterm NO_COLOR=${plain-} script -qec "setpriv --reuid=$operator /usr/local/bin/silphroad $1" /dev/null </dev/null; }
    tty_cmd status > tty.log
    grep -Fq $'\033[1;33m' tty.log
    plain=1 tty_cmd status > tty.log
    if grep -q $'\033' tty.log; then echo 'NO_COLOR ignored' >&2; exit 1; fi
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
if grep -q $'\033' log; then echo 'terminal escapes in redirected output' >&2; exit 1; fi
if [ -n "${OPERATOR-}" ]; then
    touch /run/slow-restart
    tty_cmd reup > tty.log
    rm /run/slow-restart /run/restarted
    grep -Fq 'Restarting client' tty.log
    grep -Fq $'\033[KClient restarted' tty.log
fi
# Only successful new reservations count against the per-source creation budget.
for n in 3 4 5; do
    "$bin" genkey > next.key
    if [ "$n" = 5 ]; then reject "$bin" request "$hub" "$pub" "node$n" < next.key
    else "$bin" request "$hub" "$pub" "node$n" < next.key >/dev/null; fi
done
"$bin" road map 0 30 1 >/dev/null
"$bin" road map 1 30 0 >/dev/null
systemd-analyze verify "$unit"
mkdir -m "$(sed -n 's/^RuntimeDirectoryMode=//p' "$unit")" /run/silphroad-client
start=$(sed -n 's/^ExecStart=//p' "$unit")
if [ -n "${FIREWALL-}" ]; then
    if [ -z "${OPERATOR-}" ]; then echo 'SocketUser=0' > /etc/systemd/system/silphroad-control.socket; fi
    mkdir /opt/laptop-run
    ip netns exec laptop unshare -m --propagation private bash -ec '
        mount --bind /opt/laptop-run /run/silphroad-client
        cd /run/silphroad-client
        umask 022
        exec "$1" service 192.0.2.1:51800 "$2" 42 5 1
    ' _ "$bin" "$pub" < second.key &
    advertised() { grep -Fxq '10.10.0.1 abra tcp 7742' /opt/laptop-run/services; }
    withdrawn() { test -f /opt/laptop-run/services && ! advertised; }
else
    ip netns exec laptop "$bin" client 192.0.2.1:51800 "$pub" 42 5 1 0 < second.key &
fi
connected() { "$bin" status 2>/dev/null | grep -q 'Hub: Connected'; }
peer_ready() { client_cmd status | grep -Fq 10.10.0.2; }
no_peer() { connected && ! peer_ready; }
seen() { "$bin" devices | grep -q 'workstation.*Connected'; }
for attempt in 1 2; do
    (cd /run/silphroad-client && exec $start) &
    client=$!
    wait_for connected
    wait_for seen
    tun_dev=$(ip -o link show | awk -F': ' '$2 ~ /^sr[0-9]+$/ {print $2; exit}')
    test -n "$tun_dev"
    tun_index=$(ip -o link show dev "$tun_dev" | sed -n 's/^\([0-9]*\):.*/\1/p')
    test -n "$tun_index"
    wait_for ping -c1 -W1 -q 10.10.0.2 >/dev/null
    wait_for peer_ready
    client_cmd > overview.log
    grep -Fq 'Hub: Connected' overview.log
    grep -Fq 10.10.0.2 overview.log
    if [ "$attempt" = 1 ]; then
        if [ -n "${DIAGNOSTICS-}" ]; then
            direct() { client_cmd status | grep -F '10.10.0.2' | grep -q Direct; }
            relayed() { client_cmd status | grep -F '10.10.0.2' | grep -q Relay; }
            wait_for direct
            test "$(stat -c %a /run/silphroad-client/ping.sock)" = 600
            reject setpriv --reuid=1001 /usr/local/bin/silphroad ping laptop
            "$bin" devices --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert any(m["name"]=="workstation" and m["address"]=="10.10.0.1" and m["connected"] for m in d["members"])'
            client_cmd doctor laptop > diagnosis
            grep -Fq 'Path: direct' diagnosis
            grep -Fq 'Routes: 10.10.0.2 via sr' diagnosis
            client_cmd status --json | python3 -c 'import json,sys; p=json.load(sys.stdin)["peers"]; assert any(x["name"]=="laptop" and x["path"]=="direct" for x in p)'
            kill -STOP "$client"
            rc=0
            timeout 5 "$bin" ping laptop > stalled.log 2>&1 || rc=$?
            kill -CONT "$client"
            test "$rc" = 1
            grep -q 'cannot reach local ping service' stalled.log
            nft add table ip diagnostics
            nft 'add chain ip diagnostics out { type filter hook output priority 0; }'
            nft add rule ip diagnostics out ip daddr 10.10.0.2 ip protocol icmp drop
            reject ping -c1 -W1 10.10.0.2
            client_cmd ping laptop.road > direct.log
            grep -Ei 'direct.*ms|ms.*direct' direct.log
            # The hub shares this namespace. Preserve its relay traffic only.
            nft add rule ip diagnostics out ip daddr 192.0.2.2 udp sport != 51800 drop
            wait_for relayed
            client_cmd ping 10.10.0.2 > relay.log
            grep -Ei 'relay.*ms|ms.*relay' relay.log
            nft add rule ip diagnostics out ip daddr 192.0.2.2 udp sport 51800 drop
            if client_cmd ping laptop > lost.log; then exit 1; fi
            grep -Fq '4 sent, 0 received, 100% loss' lost.log
            nft delete table ip diagnostics
            wait_for direct
        fi
        # Count only 16-byte encrypted control requests, not relay traffic.
        nft add table ip silph_test
        nft 'add chain ip silph_test out { type filter hook output priority 0; }'
        nft add rule ip silph_test out udp dport 51800 udp length 58 counter
        sleep 6
        polls=$(nft list chain ip silph_test out | awk '/counter packets/ {print $(NF-2)}')
        [[ $polls = 1 || $polls = 2 ]]
        if [ -n "${FIREWALL-}" ]; then
            sr_dev=$(ip -o link show | awk -F': ' '$2 ~ /^sr[0-9]+$/ {print $2; exit}')
            test -n "$sr_dev"
            test ! -e /etc/silphroad/firewall.conf
            iptables -S | grep -Fq -- "$sr_dev"
            fw_unrelated_ok
            fw_status=$("$bin" firewall status)
            reject grep -Fq 7742 <<< "$fw_status"
            reject client_cmd register abra
            reject client_cmd register unknown
            mkdir -m 755 /opt/ready
            chown "${operator:-0}" /opt/ready
            setpriv --reuid="${operator:-0}" python3 -u -c '
import selectors, socket
sel = selectors.DefaultSelector()
for port in (7742, 7743, 8443):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("10.10.0.1", port))
    s.listen(16)
    s.setblocking(False)
    sel.register(s, selectors.EVENT_READ, "tcp")
for port in (8444, 8445):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("10.10.0.1", port))
    s.setblocking(False)
    sel.register(s, selectors.EVENT_READ, "udp")
open("/opt/ready/listening", "w").close()
while True:
    for key, _ in sel.select():
        if key.data == "tcp":
            try:
                conn, _ = key.fileobj.accept()
                try:
                    conn.sendall(b"ok\n")
                finally:
                    conn.close()
            except OSError:
                pass
        else:
            try:
                _, addr = key.fileobj.recvfrom(1024)
                key.fileobj.sendto(b"pong", addr)
            except OSError:
                pass
' &
            fw_srv=$!
            wait_for test -e /opt/ready/listening
            # The operator's listener registers automatically, without restarting.
            wait_for advertised
            client_cmd register abra | grep -Fq 'Registered: abra tcp:7742'
            grep -Fq 7742 <<< "$("$bin" firewall status)"
            tcp_probe 7742
            reject tcp_probe 7743
            reject tcp_probe 8443
            reject udp_probe 8444
            # Limit access and discovery to a different peer, even on a permissive host.
            iptables -P INPUT ACCEPT
            write_fw_conf "service abra tcp 7742 ${operator:-0} 10.10.0.3"
            "$bin" firewall apply
            reject tcp_probe 7742
            wait_for withdrawn
            iptables -P INPUT DROP
            write_fw_conf "service abra tcp 7742 ${operator:-0} 10.10.0.2,10.10.0.4"
            "$bin" firewall apply
            wait_for advertised
            tcp_probe 7742
            write_fw_conf $'service abra tcp 7742 0 10.10.0.255\n'
            reject "$bin" firewall apply
            tcp_probe 7742
            write_fw_conf 'service abra tcp 7742 1 all'
            "$bin" firewall apply
            reject client_cmd register abra
            reject tcp_probe 7742
            # Custom policy replaces defaults.
            write_fw_conf $'tcp 8443\nudp 8444\n'
            "$bin" firewall apply
            fw_unrelated_ok
            iptables -S | grep -Fq -- "$sr_dev"
            fw_status=$("$bin" firewall status)
            grep -Fq 8443 <<< "$fw_status"
            grep -Fq 8444 <<< "$fw_status"
            reject grep -Fq 7742 <<< "$fw_status"
            reject tcp_probe 7742
            tcp_probe 8443
            udp_probe 8444
            reject tcp_probe 7743
            reject udp_probe 8445
            # Off policy disables Silph Road firewall rules while leaving unrelated rules intact.
            write_fw_conf $'off\n'
            "$bin" firewall apply
            fw_clean_ok
            fw_status=$("$bin" firewall status)
            grep -Eqi 'off|disabled' <<< "$fw_status"
            reject tcp_probe 7742
            reject tcp_probe 8443
            reject udp_probe 8444
            # Removing firewall.conf and reapplying restores default policy.
            rm -f /etc/silphroad/firewall.conf
            "$bin" firewall apply
            fw_unrelated_ok
            iptables -S | grep -Fq -- "$sr_dev"
            tcp_probe 7742
            reject tcp_probe 7743
            # Rebuild from the existing listener, as on a service restart.
            "$bin" firewall cleanup
            fw_clean_ok
            "$bin" firewall apply
            tcp_probe 7742
            wait_for advertised
            kill "$fw_srv"
            wait "$fw_srv" || test $? = 143
            wait_for withdrawn
            wait_for test ! -s /run/silphroad-client/offers
            reject grep -Fq 7742 <<< "$(iptables -S)"
        fi
    else
        "$bin" road revoke 0 1
        wait_for no_peer
        reject ping -c1 -W1 10.10.0.2
        if [ -n "${DIAGNOSTICS-}" ]; then
            if client_cmd ping 10.10.0.2 > revoked.log 2>&1; then exit 1; fi
            grep -Fq 'peer is not active' revoked.log
        fi
    fi
    kill "$client"
    wait "$client" || test $? = 143
    test "$(ip -o link show dev "$tun_dev" | sed -n 's/^\([0-9]*\):.*/\1/p')" = "$tun_index"
    if [ -n "${FIREWALL-}" ]; then
        "$bin" firewall cleanup
        fw_clean_ok
        "$bin" firewall status >/dev/null
    fi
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
    if ip link show dev "$tun_dev" >/dev/null 2>&1; then echo 'down left the persistent TUN' >&2; exit 1; fi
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
if [ -n "${OPERATOR-}" ]; then grep -Fxq github /var/lib/silphroad/update-url; fi
reject client_cmd reup
test ! -e "$key" && test ! -e "$unit"
"$bin" status | grep -q 'Not registered'
echo "PASS: pin, pending registration, approval, automatic grants, live peers, reconnect, removal and throttling${FIREWALL:+, firewall}"
ISOLATED
)"
