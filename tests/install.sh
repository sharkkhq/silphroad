#!/bin/bash
set -euo pipefail
if [[ ${1:-} != isolated ]]; then
    exec unshare -Urnm --propagation private bash "$0" isolated
fi
mount -t tmpfs tmpfs /opt
mount -t tmpfs tmpfs /etc/systemd/system
ip link set lo up
export BIN=$PWD/build/silphroad
installer=$PWD/dashboard/install.sh
cd /opt
export PATH=/opt:$PATH
cat > curl <<'EOF'
#!/bin/bash
cp "$BIN" "${!#}"
EOF
cat > systemctl <<'EOF'
#!/bin/bash
case $1 in
    list-units|daemon-reload) exit 0;;
    cat) exit 1;;
    enable) test "$2 $3" = '--now silphroad-mesh.service';;
    *) exit 1;;
esac
EOF
chmod +x curl systemctl
"$BIN" road init 42
"$BIN" genkey > hub.key
pub=$("$BIN" pubkey < hub.key)
"$BIN" hub 127.0.0.1:51800 < hub.key &
hub=$!
trap 'kill "$hub"' EXIT
args="127.0.0.1:51800 $pub 42 1 253"
if bash "$installer" https://example.com "$(printf '%064d' 0)" $args; then exit 1; fi
test ! -e /opt/silphroad
hash=$(sha256sum "$BIN" | cut -d' ' -f1)
"$BIN" road invite 253 | script -qefc "bash '$installer' https://example.com $hash $args" /dev/null >/dev/null
unit=/etc/systemd/system/silphroad-mesh.service
key=/opt/silphroad/node.key
test ! -e /opt/silphroad/invitation
test "$(stat -c %a "$key")" = 600
"$BIN" road approve 253 "$("$BIN" pubkey < "$key")"
if bash "$installer" https://example.com "$hash" $args; then exit 1; fi
for attempt in 1 2; do
    $(sed -n 's/^ExecStart=//p' "$unit") < "$key" &
    pid=$!
    timeout 5 sh -ec "$(sed -n "s/^ExecStartPost=\/bin\/sh -ec '\(.*\)'$/\1/p" "$unit")"
    ip -4 addr show sr0 | grep -q '10.10.0.254/24'
    kill "$pid"
    wait "$pid" || test $? = 143
done
echo 'PASS: installer digest, enrollment, identity, restart and address'
