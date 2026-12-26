#!/bin/bash
set -euo pipefail
bin=$PWD/build/silphroad
if ! unshare -Urnm true 2>/dev/null; then
    echo 'Skipping isolated lifecycle checks: user namespaces unavailable' >&2
    exit 0
fi
unshare -Urnmupf --mount-proc --propagation private bash -euo pipefail -s -- "$bin" <<'ISOLATED'
bin=$1
for dir in /run /var/lib /opt /etc/systemd/system /etc/ssh /usr/local/bin; do mount -t tmpfs tmpfs "$dir"; done
mkdir /etc/ssh/{ssh_config.d,sshd_config.d}
cd /opt
echo '127.0.0.1 localhost' > hosts
mount --bind /opt/hosts /etc/hosts
hostname workstation
ip link set lo up
cat > systemctl <<'EOF'
#!/bin/sh
case $1 in
    list-units|daemon-reload|stop) exit 0;;
    enable|restart) touch /run/enabled;;
    disable) rm -f /run/enabled;;
    is-active) test -f /run/enabled;;
    is-enabled) test -f /run/enabled || test -f /run/failed;;
    show) echo failed;;
    *) exit 1;;
esac
EOF
chmod +x systemctl
mount --bind /opt/systemctl /usr/bin/systemctl
reject() { if "$@" > /run/output 2>&1; then echo "unexpected success: $2" >&2; exit 1; fi; }
trap 'jobs -pr | xargs -r kill' EXIT
export SILPHROAD_HUB=127.0.0.1:51800
"$bin" hub init --name office --dir office
cd office
test "$(stat -c %a hub.key)" = 600
grep -q 'ExecStart=.* hub 0.0.0.0:51800' silphroad-hub.service
"$bin" devices --json | python3 -c 'import sys,json; d=json.load(sys.stdin); assert d["policy"]=="all" and not d["members"]'
reject "$bin" hub init
reject "$bin" invite --ttl 0
reject "$bin" invite --ttl -1
token=$("$bin" invite)
reject "$bin" join broken
reject "$bin" join "${token/office/tampered}"
grep -q 'invalid invitation signature' /run/output
body=${token%:*}
reject "$bin" join "$("$bin" sign-invite "${body%:*}:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" < invite.key)"
grep -q 'invalid hub key' /run/output
expired=$("$bin" invite --ttl 1)
sleep 1
reject "$bin" join "$expired"
grep -q expired /run/output
test ! -e /var/lib/silphroad/node.key
mkdir -m700 ../home
(cd ../home && "$bin" create home && "$bin" invite > invitation)
state=/var/lib/silphroad
join_road() {
    "$bin" hub "$SILPHROAD_HUB" < hub.key &
    hub=$!
    "$bin" join "$1" > /run/join &
    joining=$!
    for i in {1..120}; do
        grep -q 'Waiting for' /run/join && break
        kill -0 "$joining"
        sleep .1
    done
    grep -q 'Waiting for' /run/join
    test ! -e "$state/assignment"
    test "$(cut -d' ' -f2 "$state/identity")" = "$("$bin" pubkey < hub.key)"
    "$bin" approve workstation <<<yes
    wait "$joining"
    test "$(cut -d' ' -f1 "$state/assignment")" = "$(cut -d' ' -f2 "$state/profile")"
    kill "$hub"
    wait "$hub" || test $? = 143
}
join_road "$token"
installed=/usr/local/bin/silphroad
install -m755 "$bin" "$installed"
cp "$bin" /opt/candidate
printf 'new build' >> /opt/candidate
reject "$installed" update --rollback
"$installed" update /opt/candidate
cmp /opt/candidate "$installed"
prev=$state/silphroad.prev
cmp "$prev" "$bin"
printf corrupt >> "$prev"
reject "$installed" update --rollback
cmp /opt/candidate "$installed"
cp "$bin" "$prev"
"$installed" update --rollback
cmp "$bin" "$installed"
cmp "$bin" "$state/silphroad"
cp "$state/node.key" /run/office.key
chmod 755 "$state"
chmod 644 "$state/node.key"
mkdir /run/silphroad-client
touch /run/silphroad-client/{.presence,unrelated}
"$bin" repair > /run/report
test "$(stat -c %a "$state")" = 700
test "$(stat -c %a "$state/node.key")" = 600
test -e /run/silphroad-client/.presence
mv /run/enabled /run/failed
"$bin" repair > /run/report
test ! -e /run/silphroad-client/.presence
test -e /run/silphroad-client/unrelated
test -e /run/enabled
reject "$bin" switch ../office
reject "$bin" leave --force
"$bin" leave
test ! -e /run/enabled
cmp /run/office.key "$state/profiles/office/node.key"
cd ../home
join_road "$(cat invitation)"
cp "$state/node.key" /run/home.key
! cmp -s /run/home.key /run/office.key
"$bin" switch office
cmp /run/office.key "$state/node.key"
cmp /run/home.key "$state/profiles/home/node.key"
"$bin" leave --purge
test ! -e "$state/node.key"
test ! -e "$state/profiles/office"
"$bin" switch home
cmp /run/home.key "$state/node.key"
touch /etc/systemd/system/silphroad-control{.socket,@.service}
"$installed" uninstall
cmp /run/home.key "$state/node.key"
for file in "$installed" "$state/silphroad" /etc/systemd/system/silphroad-{control.socket,control@.service,client.service} /etc/ssh/ssh_config.d/50-silphroad.conf; do test ! -e "$file"; done
"$bin" uninstall --purge
test ! -e "$state/node.key"
test ! -e "$state/identity"
test -f hub.key && test -f road.db
ISOLATED
