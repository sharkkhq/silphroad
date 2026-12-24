# Embedded in the Linux executable. Arguments are never evaluated as shell code.
set -efu
umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
die() { echo "silphroad: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die 'run this command with sudo'
self=$1
operator=${2-${SUDO_USER-}}
[ -n "$operator" ] || die 'expected an operator or SUDO_USER'
case $self in /*) ;; *) die 'expected an absolute executable path';; esac
[ -f "$self" ] && [ -r "$self" ] && [ -s "$self" ] || die 'invalid executable'
case $(uname -sm) in
    'Linux x86_64'|'Linux aarch64') ;;
    *) die 'requires Linux x86-64 or ARM64' ;;
esac
command -v getent >/dev/null || die 'missing getent'
uid=$(id -u -- "$operator") || die "unknown operator: $operator"
case $uid in ''|0|0*|*[!0-9]*) die "operator must be a nonroot user: $operator";; esac
command -v systemctl >/dev/null || die 'missing systemctl'
systemctl list-units --no-pager >/dev/null 2>&1 || die 'systemd is not running'
bin=/usr/local/bin/silphroad
socket=silphroad-control.socket
service=silphroad-control@.service
socket_unit=/etc/systemd/system/$socket
service_unit=/etc/systemd/system/$service
home=/var/lib/silphroad
for path in "$bin" "$socket_unit" "$service_unit"; do
    [ ! -d "$path" ] || die "refusing to replace directory $path"
done
fresh_install=1
for existing in "$bin" "$socket_unit" "$service_unit" \
    /etc/systemd/system/silphroad-client.service \
    /etc/systemd/system/silphroad-mesh.service \
    "$home" /opt/silphroad; do
    if [ -e "$existing" ] || [ -L "$existing" ]; then
        fresh_install=0
        break
    fi
done
if [ ! -e /usr/local/bin ]; then mkdir -m 755 /usr/local/bin || die 'cannot create /usr/local/bin'; fi
[ -d /usr/local/bin ] && [ ! -L /usr/local/bin ] || die 'invalid /usr/local/bin'
[ -d /etc/systemd/system ] || die 'missing /etc/systemd/system'
tmp_bin= tmp_socket= tmp_service= tmp_ssh_config= tmp_home=
cleanup() {
    if [ -n "$tmp_home" ]; then rm -f "$tmp_home/update-url"; rmdir "$tmp_home"; fi
    for file in "$tmp_bin" "$tmp_socket" "$tmp_service" "$tmp_ssh_config"; do
        if [ -n "$file" ]; then rm -f "$file"; fi
    done
}
trap cleanup EXIT
tmp_bin=$(mktemp "$bin.XXXXXXXX")
install -m755 "$self" "$tmp_bin"
tmp_socket=$(mktemp "$socket_unit.XXXXXXXX")
cat > "$tmp_socket" <<EOF
[Unit]
Description=Silph Road control socket

[Socket]
ListenStream=/run/silphroad-control.sock
SocketUser=$uid
SocketGroup=0
SocketMode=0600
RemoveOnStop=yes
Accept=yes

[Install]
WantedBy=sockets.target
EOF
chmod 644 "$tmp_socket"
tmp_service=$(mktemp "$service_unit.XXXXXXXX")
cat > "$tmp_service" <<EOF
[Unit]
Description=Silph Road control session
PartOf=silphroad-control.socket
CollectMode=inactive-or-failed

[Service]
ExecStart=/usr/local/bin/silphroad control $uid
NoNewPrivileges=yes
ProtectHome=yes
PrivateTmp=yes
RuntimeMaxSec=15min
StandardInput=socket
StandardOutput=socket
StandardError=journal
EOF
chmod 644 "$tmp_service"
# Publish the initial source before committing the executable or units. A
# failed write must not make the next install look like an explicit opt-out.
if [ "$fresh_install" = 1 ]; then
    tmp_home=$(mktemp -d /var/lib/.silphroad.XXXXXXXX)
    printf 'github\n' > "$tmp_home/update-url"
    mv -T "$tmp_home" "$home" || die 'cannot initialize update source'
    tmp_home=
fi
# Stop accepted sessions too, so a former operator cannot finish a pending up.
if [ -f "$socket_unit" ]; then systemctl stop "$socket" 'silphroad-control@*.service'; fi
mv -f "$tmp_bin" "$bin" || die 'cannot install executable'
tmp_bin=
mv -f "$tmp_socket" "$socket_unit" || die 'cannot install control socket unit'
tmp_socket=
mv -f "$tmp_service" "$service_unit" || die 'cannot install control service unit'
tmp_service=
# Optional host-wide SSH client defaults: skip when ssh_config.d is absent or unwritable.
ssh_config_dir=/etc/ssh/ssh_config.d
ssh_config=$ssh_config_dir/50-silphroad.conf
if [ -d "$ssh_config_dir" ] && [ ! -L "$ssh_config_dir" ] && [ -w "$ssh_config_dir" ] && [ ! -L "$ssh_config" ]; then
    tmp_ssh_config=$(mktemp "$ssh_config.XXXXXXXX") || die 'cannot create SSH client configuration'
    cat > "$tmp_ssh_config" <<'SSHCONF'
# Managed by Silph Road
Host *.road
    ConnectTimeout 10
    ServerAliveInterval 5
    ServerAliveCountMax 3
    GlobalKnownHostsFile /run/silphroad-client/known_hosts /etc/ssh/ssh_known_hosts
SSHCONF
    chmod 644 "$tmp_ssh_config" || die 'cannot write SSH client configuration'
    mv -f "$tmp_ssh_config" "$ssh_config" || die 'cannot install SSH client configuration'
    tmp_ssh_config=
fi
systemctl daemon-reload || die 'cannot reload systemd'
systemctl enable --now "$socket" || die 'cannot enable control socket'
echo "Silph Road control installed for uid $uid."
