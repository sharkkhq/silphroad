#!/bin/sh
set -eu
umask 077
die() { echo "silphroad: $*" >&2; exit 1; }
[ "$#" -eq 7 ] || die 'expected HTTPS_ORIGIN SHA256 HUB HUB_PUBLIC_KEY ROAD_ID VERSION SLOT'
origin=$1 hash=$2 hub=$3 pub=$4 road=$5 version=$6 slot=$7
case $origin in https://?*) ;; *) die 'expected HTTPS origin';; esac
case ${origin#https://} in *[!a-z0-9.:-]*) die 'invalid origin';; esac
case $hash in *[!a-f0-9]*) die 'invalid digest';; esac
[ "${#hash}" -eq 64 ] || die 'invalid digest'
# Keep systemd arguments literal. The client validates their values before enrollment.
case $hub in ''|*[!0-9.:]*) die 'invalid hub';; esac
case $pub in ''|*[!a-zA-Z0-9+/=]*) die 'invalid hub key';; esac
for number in "$road" "$version" "$slot"; do
    case $number in ''|0?*|*[!0-9]*) die 'invalid Road ID, version or slot';; esac
done
[ "$(id -u)" = 0 ] && [ "$(uname -sm)" = 'Linux x86_64' ] && [ -c /dev/net/tun ] || die 'requires Linux x86-64, root and TUN'
for cmd in systemctl systemd-ask-password curl sha256sum; do command -v "$cmd" >/dev/null || die "missing $cmd"; done
service=silphroad-mesh.service
unit=/etc/systemd/system/$service
home=/opt/silphroad
bin=$home/silphroad
key=$home/node.key
systemctl list-units --no-pager >/dev/null || die 'systemd not running'
[ ! -e /etc/systemd/system/silphroad-client.service ] || die 'an interactive client is already installed'
if [ -e "$unit" ] || [ -L "$unit" ] || systemctl cat "$service" >/dev/null 2>&1; then die "$service already installed"; fi
mkdir -m 700 "$home" || die "cannot create $home; refusing to replace existing installation"
cd "$home"
keep=no
cleanup() {
    rm -f invitation
    if [ "$keep" = no ]; then
        rm -f silphroad node.key mesh.service update-url
        rmdir "$home"
    fi
}
trap cleanup EXIT
printf '%s\n' "$origin" > update-url
chmod 600 update-url
curl -qfsS --proto '=https' --connect-timeout 15 --max-time 300 "$origin/silphroad-linux-x86_64" -o silphroad
echo "$hash  silphroad" | sha256sum -c -
chmod 700 silphroad
"$bin" genkey > node.key
printf 'Verify this public key before approval: '
"$bin" pubkey < node.key
"$bin" check-client "$hub" "$pub" "$road" "$version" "$slot" < node.key
cat > mesh.service <<EOF
[Unit]
Description=Silph Road mesh client (Road $road slot $slot)
After=network-online.target ufw.service
Wants=network-online.target

[Service]
RuntimeDirectory=silphroad-client
RuntimeDirectoryPreserve=restart
ExecStart=$bin mesh-service $hub $pub $road $version $slot
ExecStopPost=$bin firewall cleanup
StandardInput=file:$key
Restart=always
RestartSec=5
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
systemd-ask-password --echo=no --timeout=0 "Invitation for Road $road slot $slot:" </dev/tty > invitation
IFS= read -r token < invitation || die 'missing invitation'
case ${token%=} in *[!a-zA-Z0-9+/]*) die 'invalid invitation';; esac
[ "${#token}" -eq 44 ] && [ "${token%=}" != "$token" ] || die 'invalid invitation'
unset token
# Even a lost join response can mean the hub has permanently bound this key.
keep=yes
if ! "$bin" join 0.0.0.0:0 "$hub" "$pub" "$road" "$slot" "$home/invitation" < node.key; then
    die "join unconfirmed; identity and mesh.service retained in $home. Check the dashboard before retrying."
fi
rm -f invitation
(set -C; cat mesh.service > "$unit")
chmod 644 "$unit"
systemctl daemon-reload
systemctl enable --now "$service"
echo "Silph Road installed on Device $((slot+1)) (10.10.0.$((slot+1))). Refresh the dashboard, compare the public key above, then approve the device and choose its connections."
