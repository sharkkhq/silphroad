#!/usr/bin/env bash
set -euo pipefail
umask 077
die() { echo "silphroad: $*" >&2; exit 1; }
[[ $# == 7 ]] || die 'expected HTTPS_ORIGIN SHA256 HUB HUB_PUBLIC_KEY ROAD_ID VERSION SLOT'
origin=$1 hash=$2 hub=$3 pub=$4 road=$5 version=$6 slot=$7
[[ $origin =~ ^https://[a-z0-9.-]+(:[0-9]+)?$ && $hash =~ ^[a-f0-9]{64}$ ]] || die 'invalid download parameters'
[[ $hub =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[1-9][0-9]{0,4}$ && $pub =~ ^[a-zA-Z0-9+/]{43}=$ ]] || die 'invalid hub'
[[ $road =~ ^[1-9][0-9]{0,19}$ && $version =~ ^[1-9][0-9]{0,19}$ ]] || die 'invalid Road ID or version'
[[ $slot =~ ^(0|[1-9][0-9]{0,2})$ && $slot -lt 254 ]] || die 'invalid slot'
[[ $EUID == 0 && $(uname -sm) == 'Linux x86_64' && -c /dev/net/tun ]] || die 'requires Linux x86-64, root and TUN'
for cmd in ip ss systemctl curl sha256sum; do command -v "$cmd" >/dev/null || die "missing $cmd"; done
service=silphroad-mesh.service
unit=/etc/systemd/system/$service
home=/opt/silphroad
bin=$home/silphroad
key=$home/node.key
systemctl list-units --no-pager >/dev/null || die 'systemd not running'
if [[ -e $unit || -L $unit ]] || systemctl cat "$service" &>/dev/null; then die "$service already installed"; fi
if ip link show sr0 &>/dev/null; then die 'sr0 already exists'; fi
routes=$(ip -4 route show root 10.10.0.0/24)
[[ -z $routes ]] || die 'a route already exists within 10.10.0.0/24'
listeners=$(ss -Huan 'sport = :51820')
[[ -z $listeners ]] || die 'UDP port 51820 already in use'
mkdir -m 700 "$home" || die "cannot create $home; refusing to replace existing installation"
cd "$home"
keep=no
cleanup() {
    rm -f invitation
    if [[ $keep == no ]]; then
        rm -f silphroad node.key mesh.service
        rmdir "$home"
    fi
}
trap cleanup EXIT
curl -qfsS --proto '=https' --connect-timeout 15 --max-time 300 "$origin/silphroad-linux-x86_64" -o silphroad
echo "$hash  silphroad" | sha256sum -c -
chmod 700 silphroad
"$bin" genkey > node.key
printf 'Verify this public key before approval: '
"$bin" pubkey < node.key
peers=()
for ((i=0; i<254; i++)); do
    if (( i != slot )); then peers+=("$i"); fi
done
cat > mesh.service <<EOF
[Unit]
Description=Silph Road mesh client (Road $road slot $slot)
After=network-online.target
Wants=network-online.target

[Service]
ExecStartPre=/bin/sh -ec 'test ! -e /sys/class/net/sr0; test -z "\$(ip -4 route show root 10.10.0.0/24)"'
ExecStart=$bin mesh sr0 0.0.0.0:51820 $hub $pub $road $version $slot ${peers[*]}
StandardInput=file:$key
ExecStartPost=/bin/sh -ec 'until ip link show sr0 >/dev/null 2>&1; do sleep 0.1; done; ip addr add 10.10.0.$((slot+1))/24 dev sr0; ip link set sr0 up'
TimeoutStartSec=30
Restart=always
RestartSec=5
CapabilityBoundingSet=CAP_NET_ADMIN
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
IFS= read -rs -p "Invitation for Road $road slot $slot: " token </dev/tty
echo
[[ $token =~ ^[a-zA-Z0-9+/]{43}=$ ]] || die 'invalid invitation'
printf '%s\n' "$token" > invitation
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
