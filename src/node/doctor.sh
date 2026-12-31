# Embedded as /bin/sh -c SCRIPT EXECUTABLE PEER. Never enter the operator handler.
set -efu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C
export PATH LC_ALL
run=/run/silphroad-client
peer=${1-}
readable() { [ -f "$1" ] && [ ! -L "$1" ] && [ -r "$1" ]; }
usage() { echo 'usage: silphroad doctor [NAME|NAME.road|10.10.0.N]' >&2; exit 1; }

addr= name=
case $peer in
    '') ;;
    10.10.0.*)
        octet=${peer#10.10.0.}
        case $octet in ''|0*|*[!0-9]*|????*) usage;; esac
        [ "$octet" -le 254 ] || usage
        addr=$peer;;
    *)
        case $peer in *[!a-zA-Z0-9.-]*) usage;; esac
        name=$(printf '%s' "$peer" | tr A-Z a-z)
        name=${name%.}
        name=${name%.road}
        case $name in ''|-*|*-|*.*) usage;; esac
        [ "${#name}" -le 63 ] || usage;;
esac

# Read cli.Presence once across atomic replacements. Both Linux targets are LE.
presence=
if readable "$run/.presence"; then
    presence=$(od -An -v -tu1 -N8880 "$run/.presence" | awk -v now="$(date +%s)" '
        { for (i=1; i<=NF; i++) b[n++]=$i }
        END {
            if ((n != 272 && n != 2640 && n != 3152 && n != 7472 && n != 8880) || b[16] > 1) exit 1
            for (i=7; i>=0; i--) expiry=expiry*256+b[i]
            if (expiry <= now || expiry > now+12) exit 1
            for (i=17; i<271; i++) if (b[i]>2) exit 1
            for (i=16; i<271; i++) printf "%d", b[i]
            if (n != 8880) exit
            for (i=0; i<254; i++) {
                known=b[8620+i]
                if (known == 0) printf "0"
                else if (known == 1) printf "%d", (b[7604+i*4] % 2 ? 2 : 1)
                else printf "-"
            }
        }') || presence=
fi
cli=$("$0" version --short 2>/dev/null) || cli=
client=
if readable "$run/version.info"; then
    client=$(awk '$1=="client" && NF==3 && $2~/^[0-9][a-zA-Z0-9.+-]*$/ && length($2)<=40 &&
        $3~/^[1-9][0-9]*$/ && $3<=65535 {print $2; exit}' "$run/version.info")
fi
printf 'Version: CLI %s; ' "${cli:-unknown}"
if [ -z "$presence" ]; then
    echo "running client unknown (last reported: ${client:-unknown}); check silphroad status"
elif [ -z "$client" ] || [ -z "$cli" ]; then
    echo "running client ${client:-unknown}; run silphroad update --check"
elif [ "$client" != "$cli" ]; then
    running=${client%%[-+]*}
    installed=${cli%%[-+]*}
    if awk -v r="$running" -v v="$installed" 'BEGIN {
        if (split(r,a,"[.]")!=3 || split(v,b,"[.]")!=3) exit 1
        for (i=1;i<=3;i++) if (a[i]!=b[i]) exit !(a[i]+0<b[i]+0)
        exit 1
    }'; then
        echo "running client $client is older than CLI; run silphroad reup"
    else
        echo "running client $client differs from CLI; run silphroad update --check before silphroad reup"
    fi
else
    echo "running client $client"
fi
case $presence in
    1*)
        hub=
        if readable "$run/version.info"; then
            hub=$(awk '$1=="hub" && NF==3 && $2~/^[0-9][a-zA-Z0-9.+-]*$/ && length($2)<=40 {print $2; exit}' "$run/version.info")
        fi
        echo "Hub: connected${hub:+ ($hub)}";;
    0*) echo 'Hub: reconnecting; check network access and silphroad logs';;
    *) echo 'Hub: unknown (no fresh connection report); run silphroad status or silphroad logs';;
esac

if [ -n "$peer" ]; then
    if readable "$run/peers"; then
        match=$(awk -v ip="$addr" -v name="$name" '
            NF==3 && $1~/^(0|[1-9][0-9]*)$/ && $1<254 && $2=="10.10.0." ($1+1) &&
            $3~/^[a-z0-9-]+$/ && $3!~/^-|-$/ && length($3)<=63 && (ip==$2 || "@"name=="@"$3) {
                record=$2 " " $3; count++
            }
            END {if (count==1) print record}' "$run/peers")
        if [ -n "$match" ]; then addr=${match% *}; name=${match#* }; fi
    fi
    if [ -z "$addr" ]; then
        echo "Peer: $name unknown in the local directory; check spelling, approval and reciprocal grants"
    else
        echo "Peer: ${name:-no directory name for} $addr"
    fi
fi

# firewall.link is private and may not exist on unmanaged hosts.
iface= local_ip= route_ok=
if [ ! -c /dev/net/tun ]; then
    echo 'Device: /dev/net/tun unavailable; check kernel TUN support and device access'
fi
if addresses=$(ip -o -4 addr show up 2>/dev/null); then
    links=$(printf '%s\n' "$addresses" | awk '$4~/^10\.10\.0\.[1-9][0-9]*\/24$/ {
        sub("/24$","",$4); split($4,a,"."); if (a[4]<=254) print $2, $4
    }')
    case $links in
        '') echo 'TUN: no active Road address; run silphroad up or check silphroad logs';;
        *'
'*) echo 'TUN: unknown (multiple Road interfaces); inspect ip -4 addr';;
        *)
            device=${links% *}
            if details=$(ip -d -o link show dev "$device" 2>/dev/null); then
                case "$details " in
                    *' tun type tun '*) iface=$device; local_ip=${links#* }; echo "TUN: $iface up ($local_ip)";;
                    *) echo "TUN: cannot confirm $device is a tunnel; inspect ip -d link show $device";;
                esac
            else
                echo "TUN: $device unknown; check ip -d link show $device"
            fi;;
    esac
else
    echo 'TUN: interface unknown; check iproute2 and ip -4 addr'
fi
if [ -z "$iface" ]; then
    echo 'Routes: unknown without a Road interface'
elif [ "$addr" = "$local_ip" ]; then
    echo 'Routes: target is this device; choose a different peer'
elif [ -n "$addr" ]; then
    if route=$(ip -4 route get "$addr" 2>/dev/null); then
        case " $route " in
            *" dev $iface "*"src $local_ip "*) echo "Routes: $addr via $iface"; route_ok=yes;;
            *) echo "Routes: $addr does not use $iface with source $local_ip; inspect ip route get $addr";;
        esac
    else
        echo "Routes: lookup failed; inspect ip route get $addr"
    fi
elif routes=$(ip -4 route show 10.10.0.0/24 2>/dev/null); then
    case "$routes " in
        "10.10.0.0/24 dev $iface "*) echo "Routes: 10.10.0.0/24 via $iface";;
        *) echo "Routes: missing Road subnet on $iface; inspect ip -4 route";;
    esac
else
    echo 'Routes: unknown; check ip -4 route'
fi

dns=
if [ -n "$presence" ] && readable "$run/dns.info"; then read -r dns < "$run/dns.info" || :; fi
case $dns in
    'none 0 hosts') echo 'DNS: /etc/hosts fallback (no local DNS responder)';;
    '127.53.10.10 53 hosts'|'127.53.10.10 5354 hosts'|'127.53.10.10 53 resolved'|'127.53.10.10 5354 resolved')
        server=${dns% *}
        echo "DNS: configured 127.53.10.10:${server##* } (${dns##* })";;
    *) if [ -z "$presence" ]; then echo 'DNS: configuration unknown (no fresh connection report)'
       else echo 'DNS: configuration unknown; inspect silphroad logs'; fi;;
esac
if [ -n "$presence" ] && [ -n "$name" ] && [ -n "$addr" ]; then
    if result=$(timeout 3 getent ahostsv4 "$name.road" 2>/dev/null); then
        if [ "${result%% *}" = "$addr" ]; then
            echo "DNS: $name.road resolves to $addr"
        else
            echo "DNS: $name.road returned an unexpected address; check /etc/hosts and split DNS"
        fi
    else
        case $? in
            2) echo "DNS: $name.road not found; try $addr and check /etc/hosts or resolved";;
            124) echo 'DNS: lookup timed out; check the local resolver';;
            *) echo "DNS: lookup unknown; try getent ahostsv4 $name.road";;
        esac
    fi
fi
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    echo 'Firewall: firewalld running; active rules unknown (sudo silphroad firewall status)'
    if firewall-cmd --get-zones 2>/dev/null | tr ' ' '\n' | grep -qx silphroad; then
        echo 'Firewall: firewalld silphroad zone present'
    else
        echo 'Firewall: firewalld silphroad zone not created yet (created on firewall apply)'
    fi
elif command -v ufw >/dev/null 2>&1 && command -v iptables >/dev/null 2>&1 && command -v iptables-restore >/dev/null 2>&1 &&
    { ufw status 2>/dev/null | grep -q '^Status: active' || grep -Eq '^ENABLED=yes$' /etc/ufw/ufw.conf 2>/dev/null; }; then
    echo 'Firewall: ufw active (iptables tools present); active rules unknown (sudo silphroad firewall status)'
    if [ -d /sys/module/xt_conntrack ] || grep -qx conntrack /proc/net/ip_tables_matches 2>/dev/null; then
        echo 'Firewall: xt_conntrack present'
    else
        echo 'Firewall: optional conntrack support unknown; check that host policy allows replies'
    fi
elif command -v nft >/dev/null 2>&1 &&
    { ! command -v iptables >/dev/null 2>&1 || ! command -v iptables-restore >/dev/null 2>&1 ||
      nft list chain inet filter input 2>/dev/null | grep -Eq '(hook input .* policy (drop|reject)|^[[:space:]]*(drop|reject)([[:space:]]|$))'; }; then
    echo 'Firewall: nftables tools present; active rules unknown (sudo silphroad firewall status)'
elif command -v iptables >/dev/null 2>&1 && command -v iptables-restore >/dev/null 2>&1; then
    echo 'Firewall: iptables tools present; active rules unknown (sudo silphroad firewall status)'
    if [ -d /sys/module/xt_conntrack ] || grep -qx conntrack /proc/net/ip_tables_matches 2>/dev/null; then
        echo 'Firewall: xt_conntrack present'
    else
        echo 'Firewall: optional conntrack support unknown; check that host policy allows replies'
    fi
elif command -v nft >/dev/null 2>&1; then
    echo 'Firewall: nftables tools present; active rules unknown (sudo silphroad firewall status)'
else
    echo 'Firewall: automatic rules need firewalld, nft, or iptables/iptables-restore; check host policy'
fi

path=
if [ -z "$presence" ]; then
    echo 'Path: unknown (no fresh connection report)'
elif [ -z "$peer" ]; then
    printf '%s\n' "$presence" | awk '{
        for (i=2; i<=255; i++) if (substr($0,i,1)!=0) {
            print "Path: 10.10.0." (i-1), (substr($0,i,1)==2 ? "direct" : "relay"); found=1
        }
        if (!found) print "Path: no active peers; check approval and grants"
    }'
elif [ -z "$addr" ] || [ "$addr" = "$local_ip" ]; then
    echo 'Path: unknown; choose a remote Road peer'
else
    path=$(printf '%s' "$presence" | cut -c "$((${addr##*.}+1))")
    case $path in
        2) echo 'Path: direct';;
        1) echo 'Path: relay';;
        0) echo 'Path: no active session; check both devices are up and mutually permitted';;
    esac
fi

if [ -z "$presence" ] || { [ -n "$peer" ] && [ -z "$addr" ]; }; then
    echo 'Services: unknown; check the running client and silphroad services'
    exit 0
fi
if ! readable "$run/services"; then
    echo 'Services: unknown (directory unavailable); run silphroad update --check and inspect silphroad logs'
    exit 0
fi
services=$(awk -v ip="$addr" '
    NF!=4 || $1!~/^10\.10\.0\.[1-9][0-9]*$/ || substr($1,9)+0>254 ||
    $2!~/^[a-z0-9-]+$/ || length($2)>32 || $3!~/^(tcp|udp)$/ || $4!~/^[1-9][0-9]*$/ || $4>65535 {exit 1}
    !ip || $1==ip {print $1, $2, $3, $4}' "$run/services") || {
    echo 'Services: unknown (invalid directory); check silphroad logs'
    exit 0
}
caps=
if [ "$path" = 1 ] || [ "$path" = 2 ]; then caps=$(printf '%s' "$presence" | cut -c "$((255 + ${addr##*.}))"); fi
if [ -n "$services" ]; then
    printf 'Services:\n%s\n' "$services"
    if [ "$caps" = 0 ] && [ -n "$addr" ]; then echo 'Capabilities: peer is outdated (capabilities unknown); update the peer client'; fi
    if [ "$caps" = 1 ] && [ -n "$addr" ]; then echo 'Capabilities: peer is outdated (services capability not advertised); update the peer client'; fi
elif [ "$caps" = 0 ] && [ -n "$addr" ]; then
    echo 'Services: none advertised; peer is outdated (capabilities unknown); update the peer client'
elif [ "$caps" = 1 ] && [ -n "$addr" ]; then
    echo 'Services: none advertised; peer is outdated (services capability not advertised); update the peer client'
else
    echo 'Services: none advertised'
fi
[ -n "$addr" ] && [ "$addr" != "$local_ip" ] || exit 0
port=$(printf '%s\n' "$services" | awk '$2=="abra" && $3=="tcp" {print $4; exit}')
if [ "$path" != 1 ] && [ "$path" != 2 ]; then
    echo 'Abra: reachability unknown; restore the peer session first'
elif [ -z "$port" ] && [ "$caps" = 2 ]; then
    echo "Abra: no TCP advertisement named abra; check the peer listener (default $addr:7742), then run silphroad register abra there"
elif [ -z "$port" ]; then
    echo "Abra: no TCP advertisement named abra; check the peer's client version and listener (default $addr:7742), then run silphroad register abra there"
elif [ -z "$route_ok" ]; then
    echo 'Abra: advertised; reachability unknown until the Road route is verified'
else
    # Connect only to the selected advertisement, without sending application data.
    probe_status=0
    python3 -IBS -c '
import errno, socket, sys
with socket.socket() as s:
    s.settimeout(3)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, sys.argv[1].encode())
    rc = s.connect_ex((sys.argv[2], int(sys.argv[3])))
    if rc == errno.ECONNREFUSED:
        sys.exit(3)
    if rc in (errno.EAGAIN, errno.ETIMEDOUT):
        sys.exit(4)
    if rc in (errno.EHOSTUNREACH, errno.ENETUNREACH, errno.ENETDOWN):
        sys.exit(2)
    sys.exit(bool(rc))' "$iface" "$addr" "$port" 2>/dev/null || probe_status=$?
    case $probe_status in
        0) echo "Abra: advertised; TCP $addr:$port reachable";;
        2) echo "Abra: advertised but TCP $addr:$port unreachable; check the peer listener and both firewalls";;
        3) echo "Abra: advertised but TCP $addr:$port refused; check the listener and firewall rejects on $addr";;
        4) echo "Abra: advertised but TCP $addr:$port timed out; check silphroad ping $addr and both firewalls";;
        *) echo "Abra: advertised; TCP reachability unknown (check Python 3 and socket permissions)";;
    esac
fi
