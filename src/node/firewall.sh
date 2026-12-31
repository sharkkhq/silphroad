# Embedded in the Linux executable. Only the service supplies interface details.
set -efu
umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C
export PATH LC_ALL

die() { echo "silphroad: $*" >&2; exit 1; }
action=${1-}
run=/run/silphroad-client
link=$run/firewall.link
conf=/etc/silphroad/firewall.conf
sshd_conf=/etc/ssh/sshd_config.d/50-silphroad.conf
if [ "$action" = services ]; then
    [ -r "$run/services" ] || die 'service directory unavailable; start the interactive client'
    cat "$run/services"
    exit 0
fi
[ "$(id -u)" = 0 ] || die 'run this command with sudo'

notify_offers() {
    [ -r "$run/mesh.pid" ] || return 0
    read -r pid < "$run/mesh.pid" || return 0
    case $pid in ''|0*|1|*[!0-9]*) return 0;; esac
    # Startup apply runs before signalfd is ready. Check the daemon and
    # its blocked SIGUSR1 mask before signaling a potentially stale PID.
    [ -r "/proc/$pid/cmdline" ] || return 0
    case $(tr '\0' '\n' < "/proc/$pid/cmdline" | sed -n '2p') in
        service|mesh-service) ;;
        *) return 0;;
    esac
    mask=$(awk '/^SigBlk:/ {print $2}' "/proc/$pid/status") || return 0
    [ -n "$mask" ] && [ $((0x$mask & 512)) -ne 0 ] || return 0
    kill -USR1 "$pid" 2>/dev/null || echo 'silphroad: cannot signal offer change' >&2
}

# Binding the exact Road IP as the configured UID registers a service. Neither
# wildcard listeners nor a different user taking the same port qualify.
listeners() {
    awk -v host="$1" -v policy="$2" '
        BEGIN {
            count = split(policy, lines, "\n")
            for (i = 1; i <= count; i++) {
                split(lines[i], f, " ")
                key = f[2] ":" sprintf("%02X000A0A:%04X", host, f[3]) ":" f[4]
                offers[key] = offers[key] f[1] " " f[2] " " f[3] " " f[5] "\n"
            }
        }
        $4 == "0A" || $4 == "07" {
            proto = FILENAME == "/proc/net/tcp" ? "tcp" : "udp"
            key = proto ":" $2 ":" $8
            if (key in offers && ((proto == "tcp") == ($4 == "0A"))) {
                printf "%s", offers[key]; delete offers[key]
            }
        }' /proc/net/tcp /proc/net/udp | sort -u
}
if [ "$action" = watch ]; then
    # Run outside the packet loop and in the client service cgroup.
    parent=$PPID
    while kill -0 "$parent" 2>/dev/null; do
        sleep 2
        [ -s "$run/profiles" ] && [ -s "$link" ] || continue
        read -r iface addr < "$link" || continue
        active=$(listeners "${addr##*.}" "$(cat "$run/profiles")")
        if [ "$active" != "$(cat "$run/offers")" ]; then
            "$2" firewall apply || echo 'silphroad: service firewall reconciliation failed' >&2
        fi
    done
    exit 0
fi
case $action in apply|cleanup|status) ;; *) die 'usage: silphroad firewall apply|cleanup|status';; esac

# Serialize service startup/stop, SSH toggles and manual refreshes.
exec 8>>/run/silphroad-firewall.lock
flock -w 10 8 || die 'firewall busy'
if [ "$action" = apply ]; then
    if [ "$#" = 3 ]; then
        iface=$2 addr=$3
        printf '%s\n' "$PPID" > "$run/mesh.pid"
    else
        [ -f "$link" ] && read -r iface addr < "$link" || die 'no managed tunnel; start the client first'
    fi
    case $iface in ''|*[!A-Za-z0-9_.-]*) die 'invalid Road interface';; esac
    [ "${#iface}" -le 15 ] || die 'invalid Road interface'
    octet=${addr#10.10.0.}
    case $octet in ''|0*|*[!0-9]*|????*) die 'invalid Road address';; esac
    [ "$addr" = "10.10.0.$octet" ] && [ "$octet" -le 254 ] || die 'invalid Road address'
elif [ "$action" = cleanup ]; then
    rm -f "$run/profiles" "$run/services"
    if [ -f "$run/offers" ]; then rm -f "$run/offers"; notify_offers; fi
fi

cfg_mode=default
cfg_ports=
profiles=
active=
load_config() {
    if [ ! -e "$conf" ] && [ ! -L "$conf" ]; then
        socket=/etc/systemd/system/silphroad-control.socket
        if [ -f "$socket" ]; then
            uid=$(sed -n 's/^SocketUser=\([0-9][0-9]*\)$/\1/p' "$socket")
            case $uid in ''|*[!0-9]*) die 'invalid Silph Road operator UID';; esac
            profiles="abra tcp 7742 $uid 0"
        fi
        return
    fi
    [ ! -L "$conf" ] && [ -f "$conf" ] && [ "$(stat -c '%u' "$conf")" = 0 ] || die 'expected a root-owned regular firewall configuration'
    mode=$(stat -c '%a' "$conf") || die 'cannot inspect firewall configuration'
    [ $((0$mode & 022)) = 0 ] || die 'firewall configuration must not be group or world writable'
    cfg_mode=custom
    seen='|'
    names='|'
    wire_size=4
    while IFS= read -r line || [ -n "$line" ]; do
        set -- $line
        [ "$#" != 0 ] || continue
        [ "$cfg_mode" != off ] || die 'off must be the only directive'
        if [ "$line" = off ] && [ "$seen" = '|' ]; then cfg_mode=off; continue; fi
        name=
        if [ "$1" = service ]; then
            [ "$#" = 6 ] || die 'expected service NAME PROTO PORT UID PEER_IP|all'
            name=$2 uid=$5 peers=$6
            case $name in ''|*[!a-z0-9-]*) die 'invalid service name';; esac
            [ "${#name}" -le 32 ] || die 'service name exceeds 32 bytes'
            case $names in *"|$name|"*) die "duplicate service name $name";; esac
            names="$names$name|"
            wire_size=$((wire_size + 4 + ${#name}))
            [ "$wire_size" -le 1200 ] || die 'service directory exceeds one Road packet'
            case $uid in ''|*[!0-9]*|0?*) die 'invalid service UID';; esac
            [ "${#uid}" -le 10 ] && [ "$uid" -lt 4294967295 ] || die 'invalid service UID'
            case $peers in ,*|*,|*,,*) die 'invalid peer list';; esac
            shift 2
        else
            [ "$#" = 2 ] || die 'expected PROTO PORT'
        fi
        proto=$1 port=$2
        case $proto in tcp|udp) ;; *) die 'invalid firewall protocol';; esac
        case $port in ''|0*|*[!0-9]*) die 'invalid port';; esac
        [ "${#port}" -le 5 ] && [ "$port" -le 65535 ] || die 'invalid port'
        case $seen in *"|$proto:$port|"*) die "duplicate firewall port $proto:$port";; esac
        seen="$seen$proto:$port|"
        if [ -n "$name" ]; then
            saved_ifs=$IFS
            IFS=,
            for peer in $peers; do
                oct=0
                if [ "$peers" != all ]; then
                    oct=${peer#10.10.0.}
                    case $oct in ''|0*|*[!0-9]*|????*) die 'invalid peer address';; esac
                    [ "$peer" = "10.10.0.$oct" ] && [ "$oct" -le 254 ] || die 'invalid peer address'
                fi
                profiles="${profiles}${profiles:+
}$name $proto $port $uid $oct"
            done
            IFS=$saved_ifs
        else
            cfg_ports="$cfg_ports$proto $port
"
        fi
    done < "$conf"
    [ "$seen" != '|' ] || [ "$cfg_mode" = off ] || die 'empty firewall configuration; use off to opt out'
}
if [ "$action" = apply ]; then
    load_config
    if [ -n "$profiles" ]; then active=$(listeners "$octet" "$profiles"); fi
fi

# Commit each family's jump and exceptions together without flushing host rules.
reconcile() (
    chain=$1 restore=$2 rules=$3
    legacy=
    if [ "$chain" = SILPHROAD6 ]; then
        scope='-s fd73::/16 -d fd73::/16'
        icmp='icmpv6 --icmpv6-type'
        match='-s fd73::/16 -d fd73::/16'
        # Remove the previous managed blanket exception on upgrade or cleanup.
        legacy=$(printf '%s\n' "$rules" | grep -E -- "^-A INPUT $match -i sr[A-Za-z0-9_.-]* -m comment --comment silphroad-managed -j ACCEPT$" || :)
    else
        scope="-s 10.10.0.0/24 -d ${addr-}/32"
        icmp='icmp --icmp-type'
        match='-s 10\.10\.0\.0/24 -d 10\.10\.0\.[0-9]+/32'
    fi
    owned=no
    if printf '%s\n' "$rules" | grep -Fx -- "-N $chain" >/dev/null; then
        printf '%s\n' "$rules" | grep -Fx -- "-A $chain -m comment --comment silphroad-managed -j RETURN" >/dev/null ||
            die "refusing to change an unmanaged $chain chain"
        if printf '%s\n' "$rules" | awk -v chain="$chain" '$1=="-A" && $2==chain && !/ -m comment --comment silphroad-managed -j (RETURN|ACCEPT|DROP)$/ {foreign=1} END {exit !foreign}'; then
            die "refusing to replace foreign rules in $chain"
        fi
        owned=yes
    fi
    jumps=$(printf '%s\n' "$rules" | grep -E -- "^-A INPUT $match -i [A-Za-z0-9_.-]+ -m comment --comment silphroad-managed -j $chain$" || :)
    references=$(printf '%s\n' "$rules" | grep -E -- " -(j|g) $chain$" || :)
    [ "$references" = "$jumps" ] || die "refusing to modify $chain with foreign references"
    if [ "$action" = status ]; then
        if [ -n "$jumps" ]; then
            ports=$(printf '%s\n' "$rules" | sed -n 's/^-A SILPHROAD -p \([a-z]*\) .* --dport \([0-9]*\) -m comment --comment silphroad-managed -j ACCEPT$/\1:\2/p' | tr '\n' ' ')
            replies='replies follow host policy'
            if printf '%s\n' "$rules" | grep -q '^-A SILPHROAD -m conntrack '; then replies=replies; fi
            printf 'Firewall: active (ping, %s)%s\n' "$replies" "${ports:+ ${ports% }}"
            if [ -s "$run/offers" ]; then
                awk '{print "Serving:", $1, $2 ":" $3, ($4 == 0 ? "all Road peers" : "10.10.0." $4)}' "$run/offers"
            fi
        elif [ "$owned" = yes ]; then
            echo 'Firewall: inactive (INPUT rule missing; run sudo silphroad firewall apply)'
        else
            echo 'Firewall: off (unmanaged)'
        fi
        exit 0
    fi

    if [ "$action" = cleanup ] && [ "$owned" = no ] && [ -z "$legacy" ]; then exit 0; fi
    transaction=$({
        echo '*filter'
        if [ -n "$legacy" ]; then printf '%s\n' "$legacy" | sed 's/^-A INPUT /-D INPUT /'; fi
        if [ "$owned" = yes ]; then
            printf '%s\n' "$jumps" | sed -n 's/^-A INPUT /-D INPUT /p'
            echo "-F $chain"
        else
            echo "-N $chain"
        fi
        if [ "$action" = cleanup ]; then
            echo "-X $chain"
        else
            printf '%s\n' "$active" | while read -r name proto port peer; do
                [ -n "$name" ] || continue
                if [ "$peer" = 0 ]; then
                    echo "-A $chain -p $proto --dport $port -j ACCEPT"
                else
                    source=10.10.0.$peer/32
                    # The mesh validates the Road prefix and encodes the host in the low byte.
                    if [ "$chain" = SILPHROAD6 ]; then source=$(printf '::%x/::ff' "$peer"); fi
                    echo "-A $chain -s $source -p $proto --dport $port -j ACCEPT"
                fi
            done
            # Enforce peer restrictions even before the listener is observed on permissive hosts.
            printf '%s\n' "$profiles" | awk -v chain="$chain" '$5 > 0 && !seen[$2,$3]++ {print "-A",chain,"-p",$2,"--dport",$3,"-j DROP"}'
            echo "-A $chain -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
            echo "-A $chain -p $icmp echo-request -j ACCEPT"
            if [ "$cfg_mode" = custom ]; then
                printf '%s\n' "$cfg_ports" | while read -r proto port; do
                    [ -n "$proto" ] || continue
                    echo "-A $chain -p $proto --dport $port -j ACCEPT"
                done
            else
                if [ -f "$sshd_conf" ]; then echo "-A $chain -p tcp --dport 22 -j ACCEPT"; fi
            fi
            echo "-A $chain -j RETURN"
            echo "-I INPUT 1 $scope -i $iface -m comment --comment silphroad-managed -j $chain"
        fi
        echo COMMIT
    } | sed "/^-A $chain /s/ -j / -m comment --comment silphroad-managed -j /")
    if ! printf '%s\n' "$transaction" | "$restore" -w 5 --noflush; then
        # Some kernels omit xt_conntrack. Retry the atomic transaction with only
        # the optional reply exception removed, never a stateless TCP/UDP allow.
        [ "$action" = apply ] || die 'cannot remove Road firewall rules'
        printf '%s\n' "$transaction" | sed "/^-A $chain -m conntrack /d" | "$restore" -w 5 --noflush || die 'cannot commit Road firewall rules'
        echo 'Firewall: conntrack rule unavailable; replies follow host policy' >&2
    fi
)

if [ "$action" = apply ] && [ "$cfg_mode" = off ]; then
    rm -f "$run/profiles"
    if [ -f "$run/offers" ]; then rm -f "$run/offers"; notify_offers; fi
    printf '%s %s\n' "$iface" "$addr" > "$link"
    action=cleanup
fi
if [ "$action" != status ] && [ -r /proc/net/if_inet6 ] && command -v ip6tables >/dev/null && command -v ip6tables-restore >/dev/null && rules6=$(ip6tables -w 5 -S 2>/dev/null); then
    reconcile SILPHROAD6 ip6tables-restore "$rules6"
fi
if ! command -v iptables >/dev/null || ! command -v iptables-restore >/dev/null; then
    echo 'Firewall: unmanaged (iptables or iptables-restore unavailable)' >&2
    exit 0
fi
rules=$(iptables -w 5 -S) || die 'cannot read INPUT firewall rules'
reconcile SILPHROAD iptables-restore "$rules"
if [ "$action" = apply ]; then
    printf '%s %s\n' "$iface" "$addr" > "$link"
    printf '%s' "$profiles" > "$run/profiles.new"
    : > "$run/offers.new"
    if [ -n "$active" ]; then printf '%s\n' "$active" > "$run/offers.new"; fi
    if cmp -s "$run/offers.new" "$run/offers"; then
        rm -f "$run/offers.new"
    else
        mv -f "$run/offers.new" "$run/offers"
        notify_offers
    fi
    mv -f "$run/profiles.new" "$run/profiles"
fi
