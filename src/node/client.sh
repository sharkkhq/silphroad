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
ssh_client_dir=/etc/ssh/ssh_config.d
ssh_client_conf=$ssh_client_dir/50-silphroad.conf
sshd_dir=/etc/ssh/sshd_config.d
sshd_conf=$sshd_dir/50-silphroad.conf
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
ssh_client_conf_body() {
    cat <<'SSHCONF'
# Managed by Silph Road
Host *.road
    GlobalKnownHostsFile /run/silphroad-client/known_hosts /etc/ssh/ssh_known_hosts
SSHCONF
}
# Keep the machine-wide Road SSH client defaults in step with the installed client.
# Voluntarily skips unwritable or absent ssh_config.d directories.
write_ssh_client_conf() {
    [ -d "$ssh_client_dir" ] && [ ! -L "$ssh_client_dir" ] || return 0
    [ -w "$ssh_client_dir" ] || return 0
    [ ! -L "$ssh_client_conf" ] || return 0
    if [ -f "$ssh_client_conf" ] && ssh_client_conf_body | cmp -s - "$ssh_client_conf"; then return 0; fi
    conf_tmp=$(mktemp "$ssh_client_conf.XXXXXXXX") || return 0
    if ! ssh_client_conf_body > "$conf_tmp" || ! chmod 644 "$conf_tmp"; then
        rm -f "$conf_tmp"
        die 'cannot install SSH client configuration'
    fi
    mv -f "$conf_tmp" "$ssh_client_conf" || { rm -f "$conf_tmp"; die 'cannot install SSH client configuration'; }
}
unit_body() {
    cat <<'UNIT'
[Unit]
Description=Silph Road client
After=network-online.target
Wants=network-online.target

[Service]
RuntimeDirectory=silphroad-client
RuntimeDirectoryMode=0755
WorkingDirectory=/run/silphroad-client
ExecStart=/var/lib/silphroad/silphroad resume
Restart=always
RestartSec=5
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
ExecStopPost=-/var/lib/silphroad/silphroad dns-cleanup
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
UNIT
}
# Write the service unit when missing or stale so existing installs upgrade on `up` or `reup`.
install_unit() {
    if [ -f "$unit" ] && [ ! -L "$unit" ] && unit_body | cmp -s - "$unit"; then return 0; fi
    if [ -L "$unit" ] || [ -d "$unit" ]; then die "refusing to replace $unit"; fi
    unit_tmp=$(mktemp "$unit.XXXXXXXX") || die 'cannot create unit file'
    if ! unit_body > "$unit_tmp" || ! chmod 644 "$unit_tmp"; then
        rm -f "$unit_tmp"
        die 'cannot write unit file'
    fi
    mv -f "$unit_tmp" "$unit" || { rm -f "$unit_tmp"; die 'cannot install unit file'; }
    systemctl daemon-reload
}
install_bin() {
    if [ -f "$bin" ] && [ ! -L "$bin" ] && [ "$(stat -c '%u:%a' "$bin")" = 0:700 ] && cmp -s "$self" "$bin"; then return 0; fi
    if [ -L "$bin" ] || [ -d "$bin" ]; then die "refusing to replace $bin"; fi
    bin_tmp=$(mktemp "$home/.client.XXXXXXXX") || die 'cannot copy client executable'
    if ! cp "$self" "$bin_tmp" || ! chmod 700 "$bin_tmp"; then
        rm -f "$bin_tmp"
        die 'cannot copy client executable'
    fi
    mv -f "$bin_tmp" "$bin" || { rm -f "$bin_tmp"; die 'cannot install client executable'; }
}
reload_sshd() {
    command -v systemctl >/dev/null 2>&1 || return 0
    if systemctl is-active --quiet sshd.service 2>/dev/null; then
        systemctl reload sshd.service || die 'cannot reload sshd'
    elif systemctl is-active --quiet ssh.service 2>/dev/null; then
        systemctl reload ssh.service || die 'cannot reload sshd'
    fi
    return 0
}
sshd_conf_body() {
    cat <<EOF
# Managed by Silph Road. Remove with: silphroad ssh disable
Match Address 10.10.0.0/24 User $1
    PubkeyAuthentication yes
    AuthorizedKeysFile .ssh/authorized_keys /run/silphroad-client/authorized_keys
Match all
EOF
}
[ "$(id -u)" = 0 ] || die 'run this command with sudo'
control=${4-}
operator_uid=${5-}
if [ "$control" = control ]; then
    # The control handler must return through EXIT, not exec the final command.
    exec 2>&1
    trap 'if [ "$?" = 0 ]; then printf "\002"; else printf "\003"; fi' EXIT
fi
if [ "$action" = resume ]; then
    read -r server pin name < "$home/identity"
    read -r road version slot < "$home/assignment"
    resolve
    # Runtime files are read by ssh, sshd and unprivileged status queries.
    umask 022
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
if [ "$action" = ssh-disable ]; then
    [ -z "$target" ] || die 'ssh disable takes no argument'
    if [ -d "$sshd_conf" ]; then die "refusing to remove directory $sshd_conf"; fi
    sshd_backup=
    if [ -e "$sshd_conf" ] || [ -L "$sshd_conf" ]; then
        if [ -f "$sshd_conf" ] && [ ! -L "$sshd_conf" ]; then
            sshd_backup=$(mktemp "$sshd_conf.prev.XXXXXXXX") || die 'cannot back up sshd configuration'
            if ! cp -p "$sshd_conf" "$sshd_backup"; then
                rm -f "$sshd_backup"
                die 'cannot back up sshd configuration'
            fi
        fi
        rm -f "$sshd_conf" || { if [ -n "$sshd_backup" ]; then rm -f "$sshd_backup"; fi; die 'cannot remove sshd configuration'; }
    fi
    if command -v sshd >/dev/null 2>&1; then
        if ! sshd -t; then
            if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"; fi
            die 'sshd configuration check failed after disable; restored previous configuration'
        fi
        if command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet sshd.service 2>/dev/null; then
                if ! systemctl reload sshd.service; then
                    if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"; fi
                    die 'cannot reload sshd; restored previous configuration'
                fi
            elif systemctl is-active --quiet ssh.service 2>/dev/null; then
                if ! systemctl reload ssh.service; then
                    if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"; fi
                    die 'cannot reload sshd; restored previous configuration'
                fi
            fi
        fi
    fi
    if [ -n "$sshd_backup" ]; then rm -f "$sshd_backup"; fi
    echo 'Road SSH disabled.'
    exit 0
fi
if [ "$action" = ssh-enable ]; then
    if [ "$control" = control ]; then
        # A remote operator may only enable Road SSH for their own account.
        [ -z "$target" ] || die 'ssh enable takes no user argument'
        case $operator_uid in ''|0|0*|*[!0-9]*) die 'ssh enable requires a local operator user';; esac
        ssh_user=$(getent passwd "$operator_uid" | cut -d: -f1)
        [ -n "$ssh_user" ] || die 'ssh enable requires a local operator user'
        [ "$ssh_user" != root ] || die 'root cannot enable Road SSH'
        id -u -- "$ssh_user" >/dev/null 2>&1 || die 'ssh enable requires a local operator user'
        [ "$(id -u -- "$ssh_user")" = "$operator_uid" ] || die 'not the operator user'
    else
        ssh_user=${target-}
        if [ -z "$ssh_user" ]; then
            ssh_user=${SUDO_USER-}
            [ "$ssh_user" != root ] || die 'pass the user explicitly to enable Road SSH for root'
        fi
        [ -n "$ssh_user" ] || die 'usage: silphroad ssh enable [USER]'
        if [ "$ssh_user" = root ] && [ "${target-}" != root ]; then
            die 'pass the user explicitly to enable Road SSH for root'
        fi
        id -u -- "$ssh_user" >/dev/null 2>&1 || die "unknown user: $ssh_user"
    fi
    # Keep the name safe to embed in Match User.
    case $ssh_user in ''|[!a-z_]*|*[!a-z0-9_.-]*) die 'invalid user name';; esac
    command -v sshd >/dev/null 2>&1 || die 'openssh server (sshd) is not installed'
    [ -d "$sshd_dir" ] && [ ! -L "$sshd_dir" ] || die "/etc/ssh/sshd_config.d not found"
    [ -w "$sshd_dir" ] || die '/etc/ssh/sshd_config.d is not writable'
    [ ! -d "$sshd_conf" ] || die "refusing to replace directory $sshd_conf"
    if [ ! -f /etc/ssh/ssh_host_ed25519_key.pub ]; then
        command -v ssh-keygen >/dev/null 2>&1 || die 'missing SSH host key and ssh-keygen'
        if [ -f /etc/ssh/ssh_host_ed25519_key ]; then
            pub_tmp=$(mktemp /etc/ssh/ssh_host_ed25519_key.pub.XXXXXXXX) || die 'cannot derive SSH host public key'
            if ! ssh-keygen -y -f /etc/ssh/ssh_host_ed25519_key > "$pub_tmp" || ! chmod 644 "$pub_tmp"; then
                rm -f "$pub_tmp"
                die 'cannot derive SSH host public key'
            fi
            mv -f "$pub_tmp" /etc/ssh/ssh_host_ed25519_key.pub || { rm -f "$pub_tmp"; die 'cannot install SSH host public key'; }
        else
            ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key || die 'cannot generate SSH host key'
            chmod 644 /etc/ssh/ssh_host_ed25519_key.pub || true
        fi
    fi
    write_ssh_client_conf
    sshd_tmp=$(mktemp "$sshd_conf.XXXXXXXX") || die 'cannot create sshd configuration'
    if ! sshd_conf_body "$ssh_user" > "$sshd_tmp" || ! chmod 644 "$sshd_tmp"; then
        rm -f "$sshd_tmp"
        die 'cannot write sshd configuration'
    fi
    sshd_backup=
    if [ -e "$sshd_conf" ] && [ ! -L "$sshd_conf" ]; then
        sshd_backup=$(mktemp "$sshd_conf.prev.XXXXXXXX") || { rm -f "$sshd_tmp"; die 'cannot back up sshd configuration'; }
        if ! cp -p "$sshd_conf" "$sshd_backup"; then
            rm -f "$sshd_tmp" "$sshd_backup"
            die 'cannot back up sshd configuration'
        fi
    fi
    restore_sshd_conf() {
        if [ -n "$sshd_backup" ]; then mv -f "$sshd_backup" "$sshd_conf" || rm -f "$sshd_backup"
        else rm -f "$sshd_conf"
        fi
    }
    if ! mv -f "$sshd_tmp" "$sshd_conf"; then
        rm -f "$sshd_tmp" "$sshd_backup"
        die 'cannot install sshd configuration'
    fi
    if ! sshd -t; then
        restore_sshd_conf
        die 'sshd configuration check failed'
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet sshd.service 2>/dev/null; then
            if ! systemctl reload sshd.service; then restore_sshd_conf; die 'cannot reload sshd'; fi
        elif systemctl is-active --quiet ssh.service 2>/dev/null; then
            if ! systemctl reload ssh.service; then restore_sshd_conf; die 'cannot reload sshd'; fi
        elif systemctl list-unit-files sshd.service 2>/dev/null | grep -q '^sshd\.service'; then
            if ! systemctl enable --now sshd.service; then restore_sshd_conf; die 'cannot start sshd'; fi
        elif systemctl list-unit-files ssh.service 2>/dev/null | grep -q '^ssh\.service'; then
            if ! systemctl enable --now ssh.service; then restore_sshd_conf; die 'cannot start sshd'; fi
        else
            echo 'Configured sshd; start sshd manually if not using systemd'
        fi
    else
        echo 'Configured sshd; start sshd manually if not using systemd'
    fi
    if [ -n "$sshd_backup" ]; then rm -f "$sshd_backup"; fi
    echo "Road SSH enabled for $ssh_user (10.10.0.0/24 only)."
    exit 0
fi
if [ ! -d "$home" ]; then
    if [ "$action" = ssh-key ]; then die 'not registered; run silphroad up first'; fi
    [ "$action" = up ] && [ -n "$target" ] || die 'not registered; use silphroad up HOST'
    mkdir -m 700 "$home"
fi
[ "$(stat -c '%u:%a' "$home")" = 0:700 ] && [ ! -L "$home" ] || die "expected a private root-owned $home"
cd "$home"
exec 9< .
flock -n 9 || die 'another client command is running; interrupt any pending up and retry'
if [ "$action" = down ] || [ "$action" = logout ]; then
    if [ -f "$unit" ]; then systemctl disable --now "$service"; fi
    "$self" dns-cleanup || true
    if [ "$action" = logout ]; then
        rm -f "$unit" node.key identity assignment silphroad .key .identity .assignment .client ssh_user.pub
        systemctl daemon-reload
        rm -f "$ssh_client_conf"
        if [ -e "$sshd_conf" ] && [ ! -d "$sshd_conf" ]; then
            rm -f "$sshd_conf"
            if command -v sshd >/dev/null 2>&1 && sshd -t 2>/dev/null; then reload_sshd; fi
        fi
        echo 'Local identity removed. Also remove this device on the hub.'
    else
        echo 'Disconnected'
    fi
    exit 0
fi
if [ "$action" = reup ]; then
    [ -z "$target" ] || die 'reup takes no argument'
    systemctl list-units --no-pager >/dev/null || die 'systemd is not running'
    [ ! -e /etc/systemd/system/silphroad-mesh.service ] || die 'an invitation-based client is already installed'
    [ -f identity ] || die 'not registered; use silphroad up HOST'
    [ -f node.key ] || die 'identity key missing; refusing to replace it'
    [ -f assignment ] || die 'registration incomplete; run silphroad up'
    server= pin= name=
    read -r server pin name < identity || true
    [ -n "$server" ] && [ -n "$pin" ] && [ -n "$name" ] || die 'invalid identity'
    road= version= slot=
    read -r road version slot < assignment || true
    [ -n "$road" ] && [ -n "$version" ] && [ -n "$slot" ] || die 'invalid assignment'
    case $road$version$slot in *[!0-9]*) die 'invalid assignment';; esac
    [ "$slot" -le 253 ] || die 'invalid assignment'
    install_bin
    write_ssh_client_conf
    install_unit
    systemctl enable "$service"
    systemctl restart "$service"
    echo "Client restarted (10.10.0.$((slot + 1))). Use silphroad status to check connectivity."
    exit 0
fi
if [ "$action" = ssh-key ]; then
    [ -n "$target" ] || die 'invalid SSH public key'
    [ "${#target}" = 68 ] || die 'invalid SSH public key'
    case $target in *[!A-Za-z0-9+/]*) die 'invalid SSH public key';; esac
    key_tmp=$(mktemp ssh_user.pub.XXXXXXXX) || die 'cannot write SSH public key'
    if ! printf 'ssh-ed25519 %s\n' "$target" > "$key_tmp"; then
        rm -f "$key_tmp"
        die 'cannot write SSH public key'
    fi
    mv -f "$key_tmp" ssh_user.pub || { rm -f "$key_tmp"; die 'cannot install SSH public key'; }
    exit 0
fi
systemctl list-units --no-pager >/dev/null || die 'systemd is not running'
[ ! -e /etc/systemd/system/silphroad-mesh.service ] || die 'an invitation-based client is already installed'
if [ -f assignment ]; then install_unit; fi
write_ssh_client_conf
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
install_bin
install_unit
systemctl daemon-reload
systemctl enable --now "$service"
echo "Approved: 10.10.0.$(($4 + 1)). Client started; use silphroad status to check connectivity."
