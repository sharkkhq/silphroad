#!/bin/bash
set -euo pipefail
exec unshare -Urnm --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
mount -t tmpfs tmpfs /opt
mount -t tmpfs tmpfs /etc/systemd/system
ip link set lo up
export BIN=$PWD/build/silphroad
server=$PWD/dashboard/server.mjs
export CURL=$(command -v curl)
cd /opt
export PATH=/opt:$PATH
cat > curl <<'EOF'
#!/bin/bash
set -eu
for url in "$@"; do
    if [[ $url == https://example.com/* ]]; then
        exec "$CURL" -qfsS "http://127.0.0.1:8080/${url#https://example.com/}" -o "${!#}"
    fi
done
exit 1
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
cat > sudo <<'EOF'
#!/bin/bash
exec "$@"
EOF
chmod +x curl systemctl sudo
"$BIN" road init 42
"$BIN" genkey > hub.key
pub=$("$BIN" pubkey < hub.key)
"$BIN" hub 127.0.0.1:51800 < hub.key &
hub=$!
"$BIN" genkey > password
node "$server" https://example.com 127.0.0.1:51800 "$pub" < password > listen &
api=$!
trap 'kill "$hub" "$api"' EXIT
for i in {1..100}; do grep -q Listening listen && break; sleep .05; done
"$CURL" -qfsS http://127.0.0.1:8080/install.sh -o installer
installer=$PWD/installer
args="127.0.0.1:51800 $pub 42 1 253"
if bash "$installer" https://example.com "$(printf '%064d' 0)" $args; then exit 1; fi
test ! -e /opt/silphroad
hash=$(sha256sum "$BIN" | cut -d' ' -f1)
printf 'user = "admin:%s"\n' "$(cat password)" | "$CURL" -qfsS -K - --json '{"slot":253}' http://127.0.0.1:8080/api/invite > invite.json
command=$(node -p 'require("./invite.json").command')
node -p 'require("./invite.json").invitation' | script --echo never -qefc "$command" /dev/null >/dev/null
unit=/etc/systemd/system/silphroad-mesh.service
key=/opt/silphroad/node.key
systemd-analyze verify "$unit"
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
ISOLATED
)"
