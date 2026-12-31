#!/bin/bash
set -euo pipefail

script=$(<src/node/firewall.sh)
tmp=$(mktemp -d)
trap 'rc=$?; if [ "$rc" != 0 ]; then echo "tests/firewall.sh failed (rc=$rc)" >&2; [ -s "$tmp/out" ] && { echo "--- stdout ---" >&2; cat "$tmp/out" >&2; }; [ -s "$tmp/err" ] && { echo "--- stderr ---" >&2; cat "$tmp/err" >&2; }; fi; rm -rf "$tmp"' EXIT
cd "$tmp"

mkdir -p runtime etc mockbin state
export STATE_DIR="$tmp/state"

# Redirect system paths into our isolated temp directory without touching the host.
script=${script/PATH=\/usr\/sbin:\/usr\/bin:\/sbin:\/bin/PATH=$tmp\/mockbin:\/usr\/sbin:\/usr\/bin:\/sbin:\/bin}
script=${script/run=\/run\/silphroad-client/run=$tmp\/runtime}
script=${script/conf=\/etc\/silphroad\/firewall.conf/conf=$tmp\/etc\/firewall.conf}
script=${script/sshd_conf=\/etc\/ssh\/sshd_config.d\/50-silphroad.conf/sshd_conf=$tmp\/etc\/50-silphroad.conf}
script=${script/\/run\/silphroad-firewall.lock/$tmp\/runtime\/firewall.lock}
script=${script/\/etc\/systemd\/system\/silphroad-control.socket/$tmp\/etc\/control.socket}
[[ $script == *"$tmp/mockbin"* ]]
[[ $script == *"run=$tmp/runtime"* ]]
[[ $script == *"conf=$tmp/etc/firewall.conf"* ]]
[[ $script != *'/run/silphroad-'* ]]
[[ $script != *'/etc/silphroad/'* ]]

# Rootless shims for id/stat so ownership and root checks work without sudo.
shims=$(cat <<'EOF'
id() {
    if [ "${1-}" = -u ]; then echo 0; else command id "$@"; fi
}
stat() {
    if [ "${1-}" = -c ] && [ "${2-}" = '%u' ]; then
        echo 0
    elif [ "${1-}" = -c ] && [ "${2-}" = '%a' ]; then
        echo 600
    else
        command stat "$@"
    fi
}
EOF
)

# Restrict PATH inside the subshell to mockbin + minimal coreutils directory so
# host firewall binaries never leak into auto-detection tests.
corebin="$tmp/corebin"
mkdir -p "$corebin"
for tool in awk cat cmp cp flock grep mkdir mv rm sed sh sort touch tr uname; do
    p=$(command -v "$tool" || true)
    [ -n "$p" ] && ln -sf "$p" "$corebin/$tool"
done
script=${script/\/usr\/sbin:\/usr\/bin:\/sbin:\/bin/$corebin}

reset_state() {
    rm -rf "$tmp/mockbin"/* "$tmp/state"/* "$tmp/etc"/* "$tmp/runtime"/*
    mkdir -p "$tmp/mockbin" "$tmp/state" "$tmp/etc" "$tmp/runtime"
    cat > "$tmp/mockbin/ip" <<'EOF'
#!/bin/sh
if [ "$1" = -6 ] && [ "$2" = -o ] && [ "$3" = addr ]; then
    echo "4: sr0    inet6 fd73:1122:3344:5566::2/64 scope global"
    exit 0
fi
exit 1
EOF
    chmod +x "$tmp/mockbin/ip"
}

install_mock_firewalld() {
    cat > "$tmp/mockbin/firewall-cmd" <<'EOF'
#!/bin/sh
set -eu
s="$STATE_DIR/fd"
mkdir -p "$s"
printf '%s\n' "$*" >> "$s/calls.log"
[ -f "$s/running" ] || exit 1
case "${1-}" in
    --state)
        echo running
        exit 0
        ;;
    --get-zones)
        z="public trusted"
        [ -f "$s/zone_exists" ] && z="$z silphroad"
        echo "$z"
        exit 0
        ;;
    --reload)
        touch "$s/reloaded"
        [ -f "$s/perm_zone" ] && cp "$s/perm_zone" "$s/zone_exists"
        [ -f "$s/perm_desc" ] && cp "$s/perm_desc" "$s/desc"
        echo success
        exit 0
        ;;
    --permanent)
        shift
        case "${1-}" in
            --new-zone=silphroad) touch "$s/perm_zone";;
            --zone=silphroad)
                shift
                case "${1-}" in
                    --set-description=*) printf '%s\n' "${1#--set-description=}" > "$s/perm_desc";;
                    --set-short=*|--set-target=*) ;;
                esac
                ;;
        esac
        echo success
        exit 0
        ;;
    --zone=silphroad)
        shift
        case "${1-}" in
            --get-description)
                cat "$s/desc" 2>/dev/null || true
                ;;
            --list-interfaces)
                tr '\n' ' ' < "$s/ifaces" 2>/dev/null || true
                echo
                ;;
            --change-interface=*)
                dev=${1#--change-interface=}
                printf '%s\n' "$dev" > "$s/ifaces"
                ;;
            --remove-interface=*)
                dev=${1#--remove-interface=}
                if [ -f "$s/ifaces" ]; then
                    grep -Fxv "$dev" "$s/ifaces" > "$s/ifaces.tmp" || true
                    mv "$s/ifaces.tmp" "$s/ifaces"
                fi
                ;;
            --list-rich-rules)
                cat "$s/rules" 2>/dev/null || true
                ;;
            --add-rich-rule=*)
                printf '%s\n' "${1#--add-rich-rule=}" >> "$s/rules"
                ;;
            --remove-rich-rule=*)
                rule=${1#--remove-rich-rule=}
                if [ -f "$s/rules" ]; then
                    grep -Fxv "$rule" "$s/rules" > "$s/rules.tmp" || true
                    mv "$s/rules.tmp" "$s/rules"
                fi
                ;;
        esac
        exit 0
        ;;
esac
exit 1
EOF
    chmod +x "$tmp/mockbin/firewall-cmd"
    mkdir -p "$STATE_DIR/fd"
    touch "$STATE_DIR/fd/running"
}

install_mock_nft() {
    cat > "$tmp/mockbin/nft" <<'EOF'
#!/bin/sh
set -eu
s="$STATE_DIR/nft"
mkdir -p "$s"
printf '%s\n' "$*" >> "$s/calls.log"
# Strip optional -n / -a flags
while [ $# -gt 0 ]; do
    case "$1" in
        -n|-a) shift;;
        *) break;;
    esac
done
if [ "${1-}" = list ] && [ "${2-}" = table ] && [ "${3-}" = inet ] && [ "${4-}" = silphroad ]; then
    [ -f "$s/table_silphroad" ] || exit 1
    cat "$s/table_silphroad"
    exit 0
fi
if [ "${1-}" = list ] && [ "${2-}" = table ] && [ "${3-}" = inet ] && [ "${4-}" = filter ]; then
    [ -f "$s/host_filter" ] || exit 1
    cat "$s/host_filter"
    exit 0
fi
if [ "${1-}" = list ] && [ "${2-}" = chain ] && [ "${3-}" = inet ] && [ "${4-}" = filter ] && [ "${5-}" = input ]; then
    [ -f "$s/host_filter" ] || exit 1
    cat "$s/host_filter"
    exit 0
fi
if [ "${1-}" = -f ] && [ "${2-}" = - ]; then
    tx=$(cat)
    printf '%s\n---\n' "$tx" >> "$s/tx.log"
    in_table=no
    : > "$s/table_new"
    next_h=$(cat "$s/next_handle" 2>/dev/null || echo 100)
    printf '%s\n' "$tx" | while IFS= read -r line; do
        case "$line" in
            'delete table inet silphroad')
                rm -f "$s/table_silphroad"
                ;;
            'delete rule inet filter input handle '*)
                h=${line##* }
                if [ -f "$s/host_filter" ]; then
                    grep -Ev "# handle ${h}$" "$s/host_filter" > "$s/host_filter.tmp" || true
                    mv "$s/host_filter.tmp" "$s/host_filter"
                fi
                ;;
            'insert rule inet filter input '*)
                rule=${line#insert rule inet filter input }
                if [ -f "$s/host_filter" ]; then
                    next_h=$((next_h + 1))
                    printf '%s\n' "$next_h" > "$s/next_handle"
                    awk -v r="        $rule # handle $next_h" '
                        { print }
                        /type filter hook input/ && !done { print r; done=1 }
                    ' "$s/host_filter" > "$s/host_filter.tmp"
                    mv "$s/host_filter.tmp" "$s/host_filter"
                fi
                ;;
            'table inet silphroad {')
                in_table=yes
                printf '%s\n' "$line" > "$s/table_new"
                ;;
            *)
                if [ "$in_table" = yes ]; then
                    printf '%s\n' "$line" >> "$s/table_new"
                    if [ "$line" = '}' ]; then
                        mv "$s/table_new" "$s/table_silphroad"
                        in_table=no
                    fi
                fi
                ;;
        esac
    done
    exit 0
fi
exit 1
EOF
    chmod +x "$tmp/mockbin/nft"
    mkdir -p "$STATE_DIR/nft"
}

install_mock_iptables() {
    cat > "$tmp/mockbin/iptables" <<'EOF'
#!/bin/sh
set -eu
s="$STATE_DIR/ipt"
mkdir -p "$s"
printf 'iptables %s\n' "$*" >> "$s/calls.log"
[ ! -f "$s/fail_read" ] || exit 1
cat "$s/rules4" 2>/dev/null || printf '%s\n' '-P INPUT ACCEPT'
EOF
    cat > "$tmp/mockbin/iptables-restore" <<'EOF'
#!/bin/sh
set -eu
s="$STATE_DIR/ipt"
mkdir -p "$s"
tx=$(cat)
printf '%s\n---\n' "$tx" >> "$s/tx4.log"
if [ -f "$s/fail_conntrack" ] && printf '%s\n' "$tx" | grep -q -- '-m conntrack'; then
    exit 1
fi
if printf '%s\n' "$tx" | grep -q '^-X SILPHROAD$'; then
    printf '%s\n' '-P INPUT ACCEPT' > "$s/rules4"
else
    {
        echo '-P INPUT ACCEPT'
        echo '-N SILPHROAD'
        printf '%s\n' "$tx" | sed -n 's/^-I INPUT 1 /-A INPUT /p'
        printf '%s\n' "$tx" | grep '^-A SILPHROAD ' | sed 's/ -p \(tcp\|udp\) --dport / -p \1 -m \1 --dport /' || true
    } > "$s/rules4"
fi
EOF
    cat > "$tmp/mockbin/ip6tables" <<'EOF'
#!/bin/sh
set -eu
s="$STATE_DIR/ipt"
mkdir -p "$s"
printf 'ip6tables %s\n' "$*" >> "$s/calls.log"
cat "$s/rules6" 2>/dev/null || printf '%s\n' '-P INPUT ACCEPT'
EOF
    cat > "$tmp/mockbin/ip6tables-restore" <<'EOF'
#!/bin/sh
set -eu
s="$STATE_DIR/ipt"
mkdir -p "$s"
tx=$(cat)
printf '%s\n---\n' "$tx" >> "$s/tx6.log"
if printf '%s\n' "$tx" | grep -q '^-X SILPHROAD6$'; then
    printf '%s\n' '-P INPUT ACCEPT' > "$s/rules6"
else
    {
        echo '-P INPUT ACCEPT'
        echo '-N SILPHROAD6'
        printf '%s\n' "$tx" | sed -n 's/^-I INPUT 1 /-A INPUT /p'
        printf '%s\n' "$tx" | grep '^-A SILPHROAD6 ' || true
    } > "$s/rules6"
fi
EOF
    chmod +x "$tmp/mockbin/iptables" "$tmp/mockbin/iptables-restore" "$tmp/mockbin/ip6tables" "$tmp/mockbin/ip6tables-restore"
    mkdir -p "$STATE_DIR/ipt"
}

install_mock_ufw() {
    cat > "$tmp/mockbin/ufw" <<'EOF'
#!/bin/sh
s="$STATE_DIR/ufw"
if [ -f "$s/active" ]; then
    echo 'Status: active'
else
    echo 'Status: inactive'
fi
EOF
    chmod +x "$tmp/mockbin/ufw"
    mkdir -p "$STATE_DIR/ufw"
}

run_fw() {
    /bin/sh -c "$shims
$script" silphroad "$@" > "$tmp/out" 2> "$tmp/err"
}

expect_out() { grep -Fq "$1" "$tmp/out" || { echo "STDOUT:"; cat "$tmp/out"; echo "STDERR:"; cat "$tmp/err"; echo "missing in stdout: $1" >&2; exit 1; }; }
expect_err() { grep -Fq "$1" "$tmp/err" || { echo "STDOUT:"; cat "$tmp/out"; echo "STDERR:"; cat "$tmp/err"; echo "missing in stderr: $1" >&2; exit 1; }; }

# ---------------------------------------------------------------------------
# 1. Config validation for backend directive
# ---------------------------------------------------------------------------
reset_state
printf 'backend bogus\n' > "$tmp/etc/firewall.conf"
! run_fw apply sr0 10.10.0.2
expect_err 'invalid firewall backend bogus'

printf 'backend nftables\nbackend iptables\n' > "$tmp/etc/firewall.conf"
! run_fw apply sr0 10.10.0.2
expect_err 'duplicate backend directive'

printf 'backend nftables\noff\n' > "$tmp/etc/firewall.conf"
! run_fw apply sr0 10.10.0.2
expect_err 'off must be the only directive'

# Explicit backend unavailable -> unmanaged with a single diagnostic line
printf 'backend firewalld\n' > "$tmp/etc/firewall.conf"
run_fw apply sr0 10.10.0.2
expect_err 'Firewall: unmanaged (firewalld unavailable)'
[ "$(grep -c '^Firewall: unmanaged' "$tmp/err")" = 1 ]

# No tools at all -> unmanaged
rm -f "$tmp/etc/firewall.conf"
run_fw status
expect_out 'Firewall: off (unmanaged)'

# ---------------------------------------------------------------------------
# 2. Auto-detection priority: firewalld > ufw > nftables > iptables
# ---------------------------------------------------------------------------
reset_state
install_mock_firewalld
install_mock_ufw
touch "$STATE_DIR/ufw/active"
install_mock_nft
install_mock_iptables
touch "$tmp/etc/50-silphroad.conf"
cat > "$tmp/etc/firewall.conf" <<'EOF'
tcp 22
service secret tcp 9000 1000 10.10.0.5
EOF

# First apply: creates silphroad zone + reloads once, binds sr0, adds IPv4/IPv6 rules
run_fw apply sr0 10.10.0.2
grep -q -- '--permanent --new-zone=silphroad' "$STATE_DIR/fd/calls.log"
grep -q -- '--reload' "$STATE_DIR/fd/calls.log"
grep -q -- '--zone=silphroad --change-interface=sr0' "$STATE_DIR/fd/calls.log"
grep -q 'port="22" protocol="tcp" accept' "$STATE_DIR/fd/rules"
grep -q 'priority="10" source address="10.10.0.0/24" destination address="10.10.0.2/32" port port="9000" protocol="tcp" drop' "$STATE_DIR/fd/rules"
grep -q 'icmp-type name="echo-request" accept' "$STATE_DIR/fd/rules"

run_fw status
expect_out 'Firewall: active (firewalld, ping, replies) tcp:22'

# Second apply: runtime-only (no --new-zone, no --reload)
: > "$STATE_DIR/fd/calls.log"
run_fw apply sr0 10.10.0.2
! grep -q -- '--new-zone' "$STATE_DIR/fd/calls.log"
! grep -q -- '--reload' "$STATE_DIR/fd/calls.log"

# Unmanaged silphroad zone rejected
printf 'User custom zone\n' > "$STATE_DIR/fd/desc"
! run_fw apply sr0 10.10.0.2
expect_err 'refusing to change an unmanaged silphroad firewalld zone'
printf 'Silph Road managed tunnel\n' > "$STATE_DIR/fd/desc"

# Cleanup removes rich rules and unbinds interface
run_fw cleanup
[ ! -s "$STATE_DIR/fd/rules" ]
[ ! -s "$STATE_DIR/fd/ifaces" ]
run_fw status
expect_out 'Firewall: inactive (firewalld zone unbound'

# ---------------------------------------------------------------------------
# 3. UFW auto-detection (firewalld inactive, ufw active)
# ---------------------------------------------------------------------------
rm -f "$STATE_DIR/fd/running"
run_fw apply sr0 10.10.0.2
run_fw status
expect_out 'Firewall: active (ufw, ping, replies) tcp:22'
grep -q -- '-A SILPHROAD -p tcp -m tcp --dport 9000 -m comment --comment silphroad-managed -j DROP' "$STATE_DIR/ipt/rules4"
run_fw cleanup

# ---------------------------------------------------------------------------
# 4. Native nftables auto-detection (host inet filter input policy drop)
# ---------------------------------------------------------------------------
rm -f "$STATE_DIR/ufw/active"
cat > "$STATE_DIR/nft/host_filter" <<'EOF'
table inet filter {
    chain input {
        type filter hook input priority filter; policy drop;
        iifname "lo" accept # handle 1
    }
}
EOF
run_fw apply sr0 10.10.0.2
run_fw status
expect_out 'Firewall: active (nftables, ping, replies) tcp:22'
grep -q 'type filter hook input priority filter - 1; policy accept;' "$STATE_DIR/nft/table_silphroad"
grep -q 'tcp dport 9000 drop comment "silphroad-managed"' "$STATE_DIR/nft/table_silphroad"
grep -q 'tcp dport 22 accept comment "silphroad-managed"' "$STATE_DIR/nft/host_filter"
grep -q 'iifname "lo" accept # handle 1' "$STATE_DIR/nft/host_filter"

# Re-apply replaces managed host handles without duplicating them or touching lo
before_count=$(grep -c 'silphroad-managed' "$STATE_DIR/nft/host_filter")
run_fw apply sr0 10.10.0.2
after_count=$(grep -c 'silphroad-managed' "$STATE_DIR/nft/host_filter")
[ "$before_count" = "$after_count" ]
grep -q 'iifname "lo" accept # handle 1' "$STATE_DIR/nft/host_filter"

# Foreign rule in inet silphroad is rejected
sed -i 's/}$/        tcp dport 4444 accept\n}/' "$STATE_DIR/nft/table_silphroad"
! run_fw apply sr0 10.10.0.2
expect_err 'refusing to replace foreign rules in inet silphroad'
sed -i '/tcp dport 4444 accept/d' "$STATE_DIR/nft/table_silphroad"

# Cleanup deletes table inet silphroad and managed host_filter handles, keeping lo,
# even when iptables -S fails on an nftables-only kernel.
touch "$STATE_DIR/ipt/fail_read"
run_fw cleanup
[ ! -f "$STATE_DIR/nft/table_silphroad" ]
! grep -q 'silphroad-managed' "$STATE_DIR/nft/host_filter"
grep -q 'iifname "lo" accept # handle 1' "$STATE_DIR/nft/host_filter"
rm -f "$STATE_DIR/ipt/fail_read"

# ---------------------------------------------------------------------------
# 5. iptables fallback + xt_conntrack retry + explicit backend override
# ---------------------------------------------------------------------------
rm -f "$STATE_DIR/nft/host_filter"
touch "$STATE_DIR/ipt/fail_conntrack"
run_fw apply sr0 10.10.0.2
expect_err 'Firewall: conntrack rule unavailable; replies follow host policy'
run_fw status
expect_out 'Firewall: active (ping, replies follow host policy) tcp:22'
rm -f "$STATE_DIR/ipt/fail_conntrack"

# Explicit backend override: force nftables even though iptables would be auto-selected,
# and verify stale iptables rules are cleaned up during the backend switch.
printf 'backend nftables\ntcp 22\n' > "$tmp/etc/firewall.conf"
run_fw apply sr0 10.10.0.2
run_fw status
expect_out 'Firewall: active (nftables, ping, replies) tcp:22'
! grep -q 'SILPHROAD' "$STATE_DIR/ipt/rules4"

# Mode off cleans up all backends
printf 'off\n' > "$tmp/etc/firewall.conf"
run_fw apply sr0 10.10.0.2
[ ! -f "$STATE_DIR/nft/table_silphroad" ]
! grep -q 'SILPHROAD' "$STATE_DIR/ipt/rules4"

echo "firewall.sh tests passed"
