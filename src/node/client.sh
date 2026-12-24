# Embedded in the Linux executable. Arguments are never evaluated as shell code.
set -efu
umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
self=$1 action=$2 target=${3-}
home=/var/lib/silphroad
bin=$home/silphroad
unit=/etc/systemd/system/silphroad-client.service
service=silphroad-client.service
die() { echo "silphroad: $*" >&2; exit 1; }
resolve() {
    host=${server%:*}
    port=51800
    if [ "$host" != "$server" ]; then port=${server##*:}; fi
    case $host in ''|-*|*[!a-zA-Z0-9.-]*) die 'expected a hostname or IPv4 address';; esac
    case $port in ''|*[!0-9]*) die 'invalid UDP port';; esac
    case $host in
        *[!0-9.]*)
            records=$(getent ahostsv4 "$host") || die "cannot resolve $host"
            set -- $records
            host=$1;;
    esac
    endpoint=$host:$port
}
[ "$(id -u)" = 0 ] || die 'run this command with sudo'
control=${4-}
if [ "$control" = control ]; then
    # The control handler must return through EXIT, not exec the final command.
    exec 2>&1
    trap 'if [ "$?" = 0 ]; then printf "\002"; else printf "\003"; fi' EXIT
fi
if [ "$action" = resume ]; then
    read -r server pin name < "$home/identity"
    read -r road version slot < "$home/assignment"
    resolve
    exec "$bin" service "$endpoint" "$pin" "$road" "$version" "$slot" < "$home/node.key"
fi
if [ "$action" = status ]; then
    if [ ! -f "$home/identity" ]; then echo 'Not registered'; exit 0; fi
    read -r server pin name < "$home/identity"
    echo "$name on $server"
    if [ ! -f "$home/assignment" ]; then echo 'Registration incomplete; run silphroad up'; exit 0; fi
    read -r road version slot < "$home/assignment"
    echo "Address: 10.10.0.$((slot + 1))"
    if ! systemctl is-active --quiet "$service"; then echo 'Disconnected'; exit 0; fi
    cd /run/silphroad-client || die 'service starting'
    "$self" connections
    exit 0
fi
if [ ! -d "$home" ]; then
    [ "$action" = up ] && [ -n "$target" ] || die 'not registered; use silphroad up HOST'
    mkdir -m 700 "$home"
fi
[ "$(stat -c '%u:%a' "$home")" = 0:700 ] && [ ! -L "$home" ] || die "expected a private root-owned $home"
cd "$home"
exec 9< .
flock -n 9 || die 'another client command is running; interrupt any pending up and retry'
if [ "$action" = down ] || [ "$action" = logout ]; then
    if [ -f "$unit" ]; then systemctl disable --now "$service"; fi
    if [ "$action" = logout ]; then
        rm -f "$unit" node.key identity assignment silphroad .key .identity .assignment .client
        systemctl daemon-reload
        echo 'Local identity removed. Also remove this device on the hub.'
    else
        echo 'Disconnected'
    fi
    exit 0
fi
systemctl list-units --no-pager >/dev/null || die 'systemd is not running'
[ ! -e /etc/systemd/system/silphroad-mesh.service ] || die 'an invitation-based client is already installed'
if [ -f identity ]; then
    read -r server pin name < identity
    [ -z "$target" ] || [ "$target" = "$server" ] || die 'already pinned to another server; use logout before switching'
    [ -f node.key ] || die 'identity key missing; refusing to replace it'
    if systemctl is-active --quiet "$service"; then "$self" status; exit 0; fi
    resolve
else
    [ -n "$target" ] || die 'use silphroad up HOST'
    [ ! -e "$unit" ] && [ ! -e assignment ] || die 'existing service or assignment without identity'
    server=$target
    resolve
    pin=$("$self" hub-key "$endpoint")
    printf 'Hub key for %s: %s\nCompare with the hub administrator. Type yes if it matches: ' "$server" "$pin"
    if [ "$control" = control ]; then
        printf '\001'
        [ "$(head -c 1)" = y ] || die 'hub not trusted'
    else
        read -r answer && [ "$answer" = yes ] || die 'hub not trusted'
    fi
    name=$(uname -n | cut -d. -f1 | tr 'A-Z' 'a-z')
    case $name in ''|-*|*-|*[!a-z0-9-]*) die 'invalid device hostname';; esac
    [ "${#name}" -le 63 ] || die 'hostname exceeds 63 characters'
    if [ ! -e node.key ]; then
        "$self" genkey > .key
        mv .key node.key
    fi
    printf '%s %s %s\n' "$server" "$pin" "$name" > .identity
    mv .identity identity
fi
"$self" check-client "$endpoint" "$pin" 1 1 0 < node.key
printf 'Verify this device key when approving %s: ' "$name"
"$self" pubkey < node.key
op=request
if [ -f assignment ]; then op=lookup; fi
while :; do
    reply=$("$self" "$op" "$endpoint" "$pin" "$name" < node.key) || die 'registration failed; check the hub and retry up with the same identity'
    set -- $reply
    [ "$#" = 4 ] || die 'invalid assignment'
    if [ -f assignment ]; then
        read -r road version slot < assignment
        [ "$1" = 1 ] && [ "$road" = "$2" ] && [ "$slot" = "$4" ] || die 'registration changed or removed'
        [ "$3" -ge "$version" ] || die 'Road version went backwards'
    fi
    if [ "$1" = 1 ]; then break; fi
    if [ "$op" = request ]; then echo "Waiting for the administrator to run: silphroad approve $name"; fi
    op=lookup
    sleep 3
    # Release the operation lock if the waiting CLI was interrupted.
    if [ "$control" = control ]; then printf '\004' || exit 1; fi
done
# Do not start a tunnel for an operator who disconnected during lookup.
if [ "$control" = control ]; then
    printf '\005'
    [ "$(head -c 1)" = y ] || die 'registration cancelled'
fi
printf '%s %s %s\n' "$2" "$3" "$4" > .assignment
mv .assignment assignment
cp "$self" .client
chmod 700 .client
mv .client "$bin"
if [ ! -f "$unit" ]; then
    (set -C; cat > "$unit" <<'UNIT'
[Unit]
Description=Silph Road client
After=network-online.target
Wants=network-online.target

[Service]
RuntimeDirectory=silphroad-client
RuntimeDirectoryMode=0700
WorkingDirectory=/run/silphroad-client
ExecStart=/var/lib/silphroad/silphroad resume
Restart=always
RestartSec=5
CapabilityBoundingSet=CAP_NET_ADMIN
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
UNIT
    )
    chmod 644 "$unit"
fi
systemctl daemon-reload
systemctl enable --now "$service"
echo "Approved: 10.10.0.$(($4 + 1)). Client started; use silphroad status to check connectivity."
