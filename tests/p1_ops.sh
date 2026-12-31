#!/bin/sh
set -eu
root=$PWD
bin=$root/build/silphroad
[ -x "$bin" ] || { echo 'missing build/silphroad' >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -m 700 "$tmp/home" "$tmp/hub" "$tmp/opt" "$tmp/units" "$tmp/runtime"
mkdir -p "$tmp/usr/local/bin"
ln -s /dev/null "$tmp/tun"
sed -e "s|/var/lib/silphroad|$tmp/home|g" -e "s|/run/silphroad-client|$tmp/runtime|g" \
    -e "s|/etc/systemd/system|$tmp/units|g" -e "s|/opt/silphroad|$tmp/opt|g" \
    -e "s|/usr/local/bin|$tmp/usr/local/bin|g" -e "s|/dev/net/tun|$tmp/tun|g" src/node/client.sh > "$tmp/client"
cat > "$tmp/fixtures" <<'EOF'
id() { if [ "${FAKE_ROOT-}" = 1 ] && [ "$*" = '-u' ]; then echo 0; else /usr/bin/id "$@"; fi; }
stat() { case "${FAKE_ROOT-}:$1:${2-}" in 1:-c:*%u*) /usr/bin/stat "$@" | sed 's/^[0-9][0-9]*:/0:/;s/^[0-9][0-9]*$/0/';; *) /usr/bin/stat "$@";; esac; }
ip() {
    case "$*" in
        '-4 route show table all') cat "$TEST_TMP/routes";;
        '-d -o link show dev '*) echo '4: sr0: tun type tun pi off';;
        '-o -4 addr show dev '*) echo '4: sr0 inet 10.10.0.1/24 scope global sr0';;
        *) return 1;;
    esac
}
systemctl() {
    case "$1" in
        show) if [ "$2" = '-p' ] && [ "$3" = 'ActiveState' ]; then echo inactive; elif [ -e "$TEST_TMP/pid" ]; then echo 4242; else return 1; fi;;
        is-active) if [ "$2" = --quiet ]; then shift; fi; test -e "$TEST_TMP/$2.active";;
        is-enabled) test -e "$TEST_TMP/enabled";;
        restart) if [ -e "$TEST_TMP/fail-restart" ]; then return 1; fi; if [ -e "$TEST_TMP/drop-presence" ]; then rm -f "$TEST_TMP/runtime/.presence"; fi; touch "$TEST_TMP/restarted";;
        list-units|daemon-reload|enable|link) return 0;;
        status) echo 'Active: active';;
        *) return 1;;
    esac
}
sleep() { :; }
EOF
client() { /bin/sh -c "$(cat "$tmp/fixtures")
$(cat "$tmp/client")" silphroad "$1" "$2" "${3-}" "${4-}" "${5-}"; }
root_client() { FAKE_ROOT=1 client "$@"; }
fail() { if "$@" > "$tmp/error" 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi; }
contains() { grep -Fq "$1" "$2" || { cat "$2" >&2; echo "missing: $1" >&2; exit 1; }; }
export TEST_TMP=$tmp
: > "$tmp/routes"
cat > "$tmp/fake" <<'EOF'
#!/bin/sh
case "$*" in
    'version') echo 'silphroad 1.2.3 (protocol 1)';;
    'version --short') echo 1.2.3;;
    'doctor') echo 'Peer: privatehost 10.10.0.7'; echo 'token=not-for-sharing'; echo 'private_key=private-value';;
    'status --json') echo '{"name":"privatehost","address":"10.10.0.7","peers":[{"name":"laptop","address":"10.10.0.8"}]}' ;;
    'services --json') echo '{"services":[{"name":"abra","address":"10.10.0.8","protocol":"tcp","port":7742}]}';;
esac
EOF
chmod 755 "$tmp/fake"
client "$tmp/fake" report > "$tmp/report"
contains '1.2.3' "$tmp/report"
contains 'OS/kernel' "$tmp/report"
contains 'unit status' "$tmp/report"
contains 'doctor' "$tmp/report"
contains 'status JSON' "$tmp/report"
contains 'peers JSON' "$tmp/report"
contains 'services JSON' "$tmp/report"
contains '[REDACTED]' "$tmp/report"
for value in privatehost 10.10.0.7 10.10.0.8 not-for-sharing private-value; do if grep -Fq "$value" "$tmp/report"; then echo "leaked $value" >&2; exit 1; fi; done
client "$tmp/fake" report --unredacted > "$tmp/plain"
contains privatehost "$tmp/plain"
contains 10.10.0.7 "$tmp/plain"
for value in not-for-sharing private-value; do if grep -Fq "$value" "$tmp/plain"; then exit 1; fi; done
for shell in bash zsh fish; do
    client "$bin" completion "$shell" > "$tmp/$shell"
    contains hub "$tmp/$shell"; contains peers "$tmp/$shell"; contains services "$tmp/$shell"; contains profiles "$tmp/$shell"
    case $shell in
        bash) bash -n "$tmp/$shell"; bash -c 'source "$1"; complete -p silphroad' _ "$tmp/$shell" >/dev/null;;
        zsh) if command -v zsh >/dev/null 2>&1; then zsh -n "$tmp/$shell"; fi;;
        fish) if command -v fish >/dev/null 2>&1; then fish -n "$tmp/$shell"; fi;;
    esac
done
fail client "$bin" completion invalid
(cd "$tmp/hub" && "$bin" road init 42 all && "$bin" genkey > hub.key && printf 'hub.example.com:51800\n' > hub.info)
(cd "$tmp/hub" && client "$bin" hub-ops status) > "$tmp/status"
contains 42 "$tmp/status"
(cd "$tmp/hub" && client "$bin" hub-ops backup) > "$tmp/backup-path"
backup=$(cat "$tmp/backup-path")
[ "$(stat -c %a "$backup")" = 600 ]
tar -tzf "$backup" > "$tmp/list"
contains road.db "$tmp/list"; contains hub.key "$tmp/list"
fail sh -c 'cd "$1" && /bin/sh -c "$(cat "$2/fixtures")
$(cat "$2/client")" silphroad "$3" hub-ops backup' _ "$tmp/hub" "$tmp" "$bin"
cp "$tmp/hub/road.db" "$tmp/original-db"
(cd "$tmp/hub" && "$bin" road policy manual)
(cd "$tmp/hub" && client "$bin" hub-ops restore "$backup") > "$tmp/restore"
contains 'Pre-restore backup:' "$tmp/restore"
cmp "$tmp/original-db" "$tmp/hub/road.db"
pre=$(sed -n 's/^Pre-restore backup: //p' "$tmp/restore")
[ "$(stat -c %a "$pre")" = 600 ]
python3 - "$tmp/bad.tar.gz" <<'PY'
import io,sys,tarfile
with tarfile.open(sys.argv[1],'w:gz') as t:
    m=tarfile.TarInfo('../escape'); m.size=4; t.addfile(m,io.BytesIO(b'evil'))
PY
fail sh -c 'cd "$1" && /bin/sh -c "$(cat "$2/fixtures")
$(cat "$2/client")" silphroad "$3" hub-ops restore "$2/bad.tar.gz"' _ "$tmp/hub" "$tmp" "$bin"
contains 'unsafe hub backup member' "$tmp/error"
(cd "$tmp/hub" && client "$bin" hub-ops restart)
[ -f "$tmp/restarted" ]
# Invoke preflight through the shell script but stop before any state mutation.
mkdir -m 700 "$tmp/preflight"
printf '10.10.0.0/24 dev eth9\n' > "$tmp/routes"
fail root_client "$bin" repair
contains 'overlaps an existing route' "$tmp/error"
printf '10.0.0.0/8 dev eth9\n' > "$tmp/routes"
fail root_client "$bin" repair
contains 'overlaps an existing route' "$tmp/error"
printf '10.10.0.0/24 dev sr0 proto kernel\n' > "$tmp/routes"
(cd "$tmp/preflight" && root_client "$bin" repair) > "$tmp/preflight-result"
contains 'Checked private state permissions' "$tmp/preflight-result"
: > "$tmp/routes"
# Signed and unsigned local manifests; do not modify host state.
mkdir -m 700 "$tmp/release"
cp "$bin" "$tmp/release/candidate"
chmod 755 "$tmp/release/candidate"
printf '\n' >> "$tmp/release/candidate"
openssl genpkey -algorithm ED25519 -out "$tmp/key" >/dev/null 2>&1
openssl pkey -in "$tmp/key" -pubout -out "$tmp/pub" >/dev/null 2>&1
openssl genpkey -algorithm ED25519 -out "$tmp/wrong-key" >/dev/null 2>&1
openssl pkey -in "$tmp/wrong-key" -pubout -out "$tmp/wrong-pub" >/dev/null 2>&1
case $(uname -m) in x86_64) arch=linux_x86_64;; aarch64) arch=linux_arm64;; *) exit 1;; esac
version=$("$bin" version --short)
sha=$(sha256sum "$tmp/release/candidate" | awk '{print $1}')
printf '{"version":"%s","%s":{"url":"/candidate","sha256":"%s"}}\n' "$version" "$arch" "$sha" > "$tmp/release/version.json"
openssl pkeyutl -sign -inkey "$tmp/key" -rawin -in "$tmp/release/version.json" -out "$tmp/release/version.json.sig"
cp "$bin" "$tmp/usr/local/bin/silphroad"
chmod 755 "$tmp/usr/local/bin/silphroad"
cp "$bin" "$tmp/home/silphroad"
chmod 700 "$tmp/home/silphroad"
printf '42 1 0\n' > "$tmp/home/assignment"
# The transformed shell runs as fake root; hub tests above retain the real UID.
update() { FAKE_ROOT=1 client "$bin" "$@"; }
update update "$tmp/release" > "$tmp/unsigned"
contains 'Updated Silph Road' "$tmp/unsigned"
update update "$tmp/release" > "$tmp/unsigned-again"
contains 'Already up to date' "$tmp/unsigned-again"
cp "$bin" "$tmp/usr/local/bin/silphroad"
cp "$bin" "$tmp/home/silphroad"
fail update update "$tmp/release" require-signature
contains 'no trusted release key' "$tmp/error"
fail update update "$tmp/release" signed "$tmp/wrong-pub"
contains 'signature verification failed' "$tmp/error"
cmp "$bin" "$tmp/usr/local/bin/silphroad"
update update "$tmp/release" signed "$tmp/pub" > "$tmp/signed"
contains 'Updated Silph Road' "$tmp/signed"
# Simulate a service with live baseline and a failed post-restart report.
cp "$bin" "$tmp/usr/local/bin/silphroad"
cp "$bin" "$tmp/home/silphroad"
touch "$tmp/silphroad-client.service.active" "$tmp/pid" "$tmp/drop-presence"
python3 - "$tmp/runtime/.presence" <<'PY'
import struct,sys,time
p=bytearray(272); struct.pack_into('<QQB',p,0,int(time.time())+10,1,1); open(sys.argv[1],'wb').write(p)
PY
fail update update "$tmp/release" signed "$tmp/pub"
contains 'post-restart connectivity verification failed' "$tmp/error"
cmp "$bin" "$tmp/usr/local/bin/silphroad"
cmp "$bin" "$tmp/home/silphroad"
echo 'PASS: p1 operations (report, completion, hub backup/restore, route conflicts, signatures and rollback)'
