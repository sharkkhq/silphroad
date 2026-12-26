#!/bin/bash
set -euo pipefail
exec unshare -Urnm --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
mount -t tmpfs tmpfs /run
mkdir /run/silphroad-client
mount -t tmpfs tmpfs /opt
mount -t tmpfs tmpfs /etc/systemd/system
ip link set lo up
export BIN=$PWD/build/silphroad
server=$PWD/build/dashboard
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
"$server" https://example.com 127.0.0.1:51800 "$pub" < password > listen &
api=$!
trap 'kill "$hub" "$api"' EXIT
for i in {1..100}; do grep -Eq '^Listening on 127\.0\.0\.1:[1-9][0-9]{0,4}$' listen && break; sleep .05; done
grep -Eq '^Listening on 127\.0\.0\.1:[1-9][0-9]{0,4}$' listen
"$CURL" -qfsS http://127.0.0.1:8080/install.sh -o installer
installer=$PWD/installer
args="127.0.0.1:51800 $pub 42 1 253"
if sh "$installer" https://example.com "$(printf '%064d' 0)" $args; then exit 1; fi
test ! -e /opt/silphroad
hash=$(sha256sum "$BIN" | cut -d' ' -f1)
for prefix in 10.10.0.128/25 10.0.0.0/8 10.10.0.4/32; do
    ip route add blackhole "$prefix"
    if sh "$installer" https://example.com "$hash" $args 2>err; then exit 1; fi
    grep -q 'overlaps an existing route' err
    test ! -e /opt/silphroad
    ip route del blackhole "$prefix"
done
ip route add blackhole 10.10.1.0/24
ip link add tun0 type dummy
ip link add sr0 type dummy
csrf=$(node -e 'process.stdout.write(JSON.stringify({username:"admin",password:require("fs").readFileSync("password","utf8").trim()}))' | "$CURL" -qfsS -D login.hdr -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:8080/api/login | node -p 'JSON.parse(require("fs").readFileSync(0,"utf8")).csrf')
cookie=$(sed -n 's/^Set-Cookie: \([^;]*\);.*/\1/p' login.hdr | tr -d '\r')
"$CURL" -qfsS -H "Cookie: $cookie" -H "X-CSRF-Token: $csrf" --json '{"slot":253}' http://127.0.0.1:8080/api/invite > invite.json
command=$(node -p 'require("./invite.json").command')
node -p 'require("./invite.json").invitation' | script --echo never -qefc "$command" /dev/null >/dev/null
unit=/etc/systemd/system/silphroad-mesh.service
key=/opt/silphroad/node.key
systemd-analyze verify "$unit"
test ! -e /opt/silphroad/invitation
test "$(stat -c %a "$key")" = 600
"$BIN" road approve 253 "$("$BIN" pubkey < "$key")"
if sh "$installer" https://example.com "$hash" $args; then exit 1; fi
for attempt in 1 2; do
    start=$(sed -n 's/^ExecStart=//p' "$unit")
    PATH=/nonexistent $start < "$key" &
    pid=$!
    timeout 5 sh -ec 'until ip -4 route show 10.10.0.0/24 | grep -q "dev sr1 .*src 10.10.0.254"; do sleep .05; done'
    ip link show sr1 | grep -q 'mtu 1200'
    timeout 5 sh -ec 'until test -f /run/silphroad-client/firewall.link; do sleep .05; done'
    timeout 5 sh -ec 'until test -S /run/silphroad-client/ping.sock && test -s /run/silphroad-client/.presence; do sleep .05; done'
    "$BIN" status --json | node -e 'if (!JSON.parse(require("fs").readFileSync(0)).presence_fresh) process.exit(1)'
    test ! -e /run/silphroad-client/authorized_keys
    kill "$pid"
    wait "$pid" || test $? = 143
    $(sed -n 's/^ExecStopPost=//p' "$unit")
    rm -f /run/silphroad-client/firewall.link
    test ! -e /run/silphroad-client/offers
done
ip route add blackhole 10.10.0.0/24 metric 10
if timeout 5 $start < "$key" 2>err; then exit 1; fi
grep -q 'overlaps an existing route' err
echo 'PASS: installer digest, enrollment, identity, native setup, restart and route conflicts'
ISOLATED
)"
