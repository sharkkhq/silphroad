#!/bin/bash
set -euo pipefail
bin=$PWD/build/silphroad
script=$(<src/node/doctor.sh)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir runtime
# Exercise the embedding contract as the caller, without touching a real Road.
script=${script/run=\/run\/silphroad-client/run=runtime}
[[ $script == *'run=runtime'* && $script != *'/run/silphroad-client'* ]]
fixtures=$(cat <<'EOF'
ip() {
    case "$*" in
        '-o -4 addr show up') echo '4: sr7 inet 10.10.0.1/24 scope global sr7';;
        '-d -o link show dev sr7') echo '4: sr7: tun type tun pi off';;
        '-4 route show 10.10.0.0/24') echo '10.10.0.0/24 dev sr7 proto kernel';;
        '-4 route get '*) echo "$4 dev ${route_device:-sr7} src 10.10.0.1 uid 1000";;
        *) exit 1;;
    esac
}
timeout() {
    [ "$*" = '3 getent ahostsv4 laptop.road' ] || return 2
    echo "${answer:-10.10.0.2} STREAM laptop.road"
}
python3() {
    printf '%s\n' "$4 $5 $6" > probe
    return "${probe_result:-0}"
}
EOF
)
doctor() {
    rm -f probe
    /bin/sh -c "$fixtures
$script" "$bin" "${1-}" > report
}
expect() { grep -Fq "$1" report || { cat report >&2; echo "missing: $1" >&2; exit 1; }; }
presence() {
    python3 - "$1" "${2:-1}" <<'PY'
import struct, sys, time
p = bytearray(272)
struct.pack_into('<QQB', p, 0, int(time.time()) + int(sys.argv[1]), 7, int(sys.argv[2]))
p[17+1] = 2
p[17+253] = 1
open('runtime/.presence', 'wb').write(p)
PY
}
for bad in -x 'x;touch bad' 10.10.0.0 10.10.0.255 10.10.0.01 example.com; do
    if doctor "$bad" 2>error; then exit 1; fi
    grep -q 'usage:' error
done

doctor
expect 'Hub: unknown'
expect 'Services: unknown'
(
    # POSIX function names cannot contain hyphens. Keep ufw config local too.
    script=${script//firewall-cmd/firewall_cmd}
    script=${script//\/etc\/ufw\/ufw.conf/runtime\/ufw.conf}
    fixtures+=$'\n'$(cat <<'EOF'
command() {
    case " $tools " in
        *" $2 "*) return 0;;
        *) return 1;;
    esac
}
firewall_cmd() {
    case "$1" in
        --state) [ "${running:-no}" = yes ];;
        --get-zones) echo "public ${zone:-silphroad-test} trusted";;
    esac
}
ufw() { [ "$1" = status ] && echo "Status: ${status:-inactive}"; }
EOF
)
    export tools='firewall_cmd ufw nft iptables iptables-restore'
    running=yes status=active zone=silphroad doctor
    expect 'Firewall: firewalld running'
    expect 'Firewall: firewalld silphroad zone present'
    test "$(grep -c '^Firewall:' report)" = 2
    running=yes doctor
    expect 'Firewall: firewalld silphroad zone not created yet (created on firewall apply)'
    status=active doctor
    expect 'Firewall: ufw active (iptables tools present)'
    expect 'conntrack'
    doctor
    expect 'Firewall: iptables tools present'
    expect 'conntrack'
    echo ENABLED=yes > runtime/ufw.conf
    doctor
    expect 'Firewall: ufw active'
    tools='ufw nft iptables' doctor
    expect 'Firewall: nftables tools present'
    test "$(grep -c '^Firewall:' report)" = 1
    tools='' doctor
    expect 'Firewall: automatic rules need firewalld, nft, or iptables/iptables-restore; check host policy'
    test "$(grep -c '^Firewall:' report)" = 1
)
version=$("$bin" version --short)
printf 'client %s 1\nhub 0.0.1 1\n' "$version" > runtime/version.info
printf '1 10.10.0.2 laptop\n253 10.10.0.254 last\n' > runtime/peers
echo 'none 0 hosts' > runtime/dns.info
printf '10.10.0.2 abra tcp 8123\n10.10.0.254 sync udp 1234\n' > runtime/services
presence 12
sha256sum runtime/* runtime/.presence > before
doctor
expect "running client $version"
expect 'Hub: connected'
expect 'TUN: sr7 up'
expect 'Routes: 10.10.0.0/24 via sr7'
expect 'DNS: /etc/hosts fallback'
expect 'Firewall:'
expect 'Path: 10.10.0.254 relay'
test "$(grep -c '^Path:' report)" = 2
test ! -e probe
doctor LAPTOP.road.
expect 'Path: direct'
expect 'DNS: laptop.road resolves to 10.10.0.2'
expect 'TCP 10.10.0.2:8123 reachable'
test "$(<probe)" = 'sr7 10.10.0.2 8123'
if grep -q sync report; then exit 1; fi
sha256sum -c --quiet before
probe_result=2 doctor 10.10.0.2
expect 'advertised but TCP 10.10.0.2:8123 unreachable'
probe_result=3 doctor laptop
expect 'TCP 10.10.0.2:8123 refused'
probe_result=4 doctor laptop
expect 'TCP 10.10.0.2:8123 timed out'
probe_result=127 doctor laptop
expect 'TCP reachability unknown'
answer=10.10.0.3 route_device=eth0 doctor laptop
expect 'unexpected address'
expect 'does not use sr7'
test ! -e probe
doctor last
expect 'Path: relay'
expect 'no TCP advertisement'
test ! -e probe
doctor missing
expect 'unknown in the local directory'
expect 'Services: unknown'
test ! -e probe

echo 'client 0.0.1 1' > runtime/version.info
presence 12 0
doctor 10.10.0.3
expect 'older than CLI; run silphroad reup'
expect 'Hub: reconnecting'
expect 'no active session'
for seconds in -1 60; do
    presence "$seconds"
    doctor laptop
    expect 'Hub: unknown'
    expect 'Path: unknown'
    expect 'DNS: configuration unknown'
    expect 'Services: unknown'
    test ! -e probe
done
presence 12
truncate -s 271 runtime/.presence
doctor laptop
expect 'Hub: unknown'
test ! -e probe
presence 12
echo '127.53.10.10 5354 resolved' > runtime/dns.info
echo '10.10.0.2 abra tcp 65536' > runtime/services
doctor laptop
expect 'Services: unknown'
test ! -e probe
expect '127.53.10.10:5354 (resolved)'
: > runtime/services
doctor laptop
expect 'Services: none advertised'
expect 'no TCP advertisement'
rm runtime/services
doctor laptop
expect 'Services: unknown'
