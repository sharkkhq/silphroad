#!/bin/bash
set -euo pipefail

repo_root=$PWD
sapphire_root=${SAPPHIRE_ROOT:-$HOME/Sharkk/sapphire-wt/silphroad}
arch=${ARCH:-$(uname -m)}
case $arch in
    x86_64) target=sysv_x64 ;;
    aarch64) target=aapcs64 ;;
    *) echo "unsupported arch: $arch" >&2; exit 1 ;;
esac

test -x "$repo_root/build/silphroad" || { echo "missing build/silphroad" >&2; exit 1; }
test -x "$repo_root/build/dashboard" || { echo "missing build/dashboard" >&2; exit 1; }
test -x "$sapphire_root/sapphire" || { echo "missing $sapphire_root/sapphire" >&2; exit 1; }

tmpdir=$(mktemp -d)
cleanup_host() { rm -rf "$tmpdir"; }
trap cleanup_host EXIT

# Build one older silphroad binary (0.0.9+1111111) into $tmpdir without mutating build/.
mkdir -p "$tmpdir/asm"
for f in "$repo_root"/build/*.asm; do
    base=$(basename "$f")
    [ "$base" = version.asm ] && continue
    cp "$f" "$tmpdir/asm/$base"
done
SILPHROAD_VERSION=0.0.9 SILPHROAD_COMMIT=1111111 SILPHROAD_DIRTY=0 \
    sh "$repo_root/scripts/gen_version.sh" "$tmpdir/asm/version.asm"
"$sapphire_root/sapphire" build "$repo_root/src/node/main.asm" -t "$target" \
    -I "$sapphire_root" -I "$tmpdir/asm" \
    -I "$repo_root/src/node" -I "$repo_root/src/dashboard" \
    -o "$tmpdir/silphroad-old"
chmod 0755 "$tmpdir/silphroad-old"

v_old=$("$tmpdir/silphroad-old" version --short)
v_new=$("$repo_root/build/silphroad" version --short)
test "$v_old" = '0.0.9+1111111'
test -n "$v_new" && test "$v_new" != "$v_old"

# Also verify release artifacts packaging against the built binaries.
SILPHROAD_SKIP_BUILD=1 sh "$repo_root/scripts/release.sh" artifacts "$tmpdir/dist"
grep -Fq "\"version\":\"$v_new\"" "$tmpdir/dist/version.json"
(cd "$tmpdir/dist" && sha256sum -c SHA256SUMS >/dev/null)

# Run isolated namespace tests; inner script uses $tmpdir passed via environment.
export UPDATE_TMPDIR=$tmpdir UPDATE_REPO=$repo_root UPDATE_V_OLD=$v_old UPDATE_V_NEW=$v_new UPDATE_ARCH=$arch
unshare --map-auto -Urnmupf --mount-proc --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
repo=$UPDATE_REPO
tmpdir=$UPDATE_TMPDIR
bin=$repo/build/silphroad
old_bin=$tmpdir/silphroad-old
api=$repo/build/dashboard
v_old=$UPDATE_V_OLD
v_new=$UPDATE_V_NEW

for dir in /run /var/lib /opt /etc/systemd/system /usr/local/bin; do mount -t tmpfs tmpfs "$dir"; done
cd /opt
hostname workstation
ip link set lo up
ip link add host0 type veth peer name host1
ip addr add 192.0.2.1/24 dev host0
ip link set host0 up
ip link set host1 up
echo '192.0.2.1 jumpgate' > /opt/hosts
mount --bind /opt/hosts /etc/hosts

cat > /opt/systemctl <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> /run/systemctl.log
case $1 in
    list-units|daemon-reload) exit 0;;
    enable)
        case $* in
            'enable --now silphroad-control.socket'|'enable silphroad-control.socket') touch /run/ctrl-enabled; exit 0;;
            'enable silphroad-client.service'|'enable --now silphroad-client.service') touch /run/enabled; exit 0;;
            'enable silphroad-mesh.service'|'enable --now silphroad-mesh.service') touch /run/mesh-enabled; exit 0;;
            *) exit 1;;
        esac;;
    restart)
        case $2 in
            silphroad-client.service)
                if [ -e /run/fail-client-restart ]; then exit 1; fi
                touch /run/restarted; exit 0;;
            silphroad-mesh.service) touch /run/mesh-restarted; exit 0;;
            *) exit 1;;
        esac;;
    stop)
        case $* in
            'stop silphroad-control.socket silphroad-control@*.service') rm -f /run/ctrl-enabled; exit 0;;
            'stop silphroad-client.service') rm -f /run/enabled; exit 0;;
            'stop silphroad-mesh.service') rm -f /run/mesh-enabled; exit 0;;
            *) exit 1;;
        esac;;
    disable)
        case $2 in
            --now)
                case $3 in
                    silphroad-client.service) rm -f /run/enabled; exit 0;;
                    silphroad-mesh.service) rm -f /run/mesh-enabled; exit 0;;
                    *) exit 1;;
                esac;;
            *) exit 1;;
        esac;;
    is-active|is-enabled)
        if [ "${2-}" = --quiet ]; then shift; fi
        case $2 in
            silphroad-control.socket) test -e /run/ctrl-enabled;;
            silphroad-client.service) test -e /run/enabled;;
            silphroad-mesh.service) test -e /run/mesh-enabled;;
            *) exit 1;;
        esac;;
    *) exit 1;;
esac
EOF
chmod 0755 /opt/systemctl
mount --bind /opt/systemctl /usr/bin/systemctl

# Save real curl and install a strict HTTPS->loopback test shim.
real_curl=$(command -v curl)
cp "$real_curl" /opt/curl.real
chmod 0755 /opt/curl.real
touch /run/curl.log
chmod 666 /run/curl.log
cat > /opt/curl <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> /run/curl.log
has_proto=0
has_proto_redir=0
has_location=0
has_tls=0
prev=""
out_file=""
mode=""
fwd_args=()
skip_next=0
for a in "$@"; do
    if [[ $skip_next -eq 1 ]]; then
        if [[ "$prev" == "--proto" && "$a" == "=https" ]]; then has_proto=1; fi
        if [[ "$prev" == "--proto-redir" && "$a" == "=https" ]]; then has_proto_redir=1; fi
        skip_next=0
        prev="$a"
        continue
    fi
    case "$a" in
        --proto)
            skip_next=1
            prev="$a"
            continue
            ;;
        --proto=https)
            has_proto=1
            prev="$a"
            continue
            ;;
        --proto-redir)
            skip_next=1
            prev="$a"
            continue
            ;;
        --proto-redir==https|--proto-redir=https)
            has_proto_redir=1
            prev="$a"
            continue
            ;;
        --proto-redir=*)
            prev="$a"
            continue
            ;;
        --tlsv1.2)
            has_tls=1
            prev="$a"
            continue
            ;;
        -o|--output)
            prev="$a"
            fwd_args+=("$a")
            continue
            ;;
        -*L*|--location)
            has_location=1
            ;;
    esac
    if [[ "$prev" == "-o" || "$prev" == "--output" ]]; then
        out_file="$a"
    fi
    prev="$a"
    case "$a" in
        https://road.example.com/*)
            fwd_args+=("http://127.0.0.1:8080/${a#https://road.example.com/}")
            ;;
        https://github.com/sharkkhq/silphroad/releases/latest/download/*)
            fwd_args+=("http://127.0.0.1:8080/${a#https://github.com/sharkkhq/silphroad/releases/latest/download/}")
            ;;
        https://bad-sha.example.com/version.json)
            mode="bad_sha"
            fwd_args+=("http://127.0.0.1:8080/version.json")
            ;;
        https://bad-sha.example.com/*)
            fwd_args+=("http://127.0.0.1:8080/${a#https://bad-sha.example.com/}")
            ;;
        https://bad-ver.example.com/version.json)
            mode="bad_ver"
            fwd_args+=("http://127.0.0.1:8080/version.json")
            ;;
        https://bad-ver.example.com/*)
            fwd_args+=("http://127.0.0.1:8080/${a#https://bad-ver.example.com/}")
            ;;
        *)
            fwd_args+=("$a")
            ;;
    esac
done
test "$has_proto" = 1 || { echo "stub curl: missing --proto =https" >&2; exit 2; }
test "$has_tls" = 1 || { echo "stub curl: missing --tlsv1.2" >&2; exit 2; }
if [[ "$has_location" = 1 ]]; then
    test "$has_proto_redir" = 1 || { echo "stub curl: missing --proto-redir =https with -L" >&2; exit 2; }
fi
if [[ -n "$mode" ]]; then
    # Fetch JSON to stdout regardless of -o so we can tamper cleanly.
    json_args=()
    skip=0
    for a in "${fwd_args[@]}"; do
        if [[ $skip -eq 1 ]]; then skip=0; continue; fi
        if [[ "$a" == "-o" || "$a" == "--output" ]]; then skip=1; continue; fi
        json_args+=("$a")
    done
    body=$(/opt/curl.real "${json_args[@]}")
    if [[ "$mode" == "bad_sha" ]]; then
        body=$(printf '%s' "$body" | sed 's/"sha256":"[0-9a-f]*"/"sha256":"0000000000000000000000000000000000000000000000000000000000000000"/')
    else
        body=$(printf '%s' "$body" | sed 's/"version":"[^"]*"/"version":"9.9.9+deadbeef"/')
    fi
    if [[ -n "$out_file" ]]; then
        printf '%s\n' "$body" > "$out_file"
    else
        printf '%s\n' "$body"
    fi
    exit 0
fi
exec /opt/curl.real "${fwd_args[@]}"
EOF
chmod 0755 /opt/curl
mount --bind /opt/curl "$real_curl"

reject() { if "$@" >/dev/null 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi; }
wait_for() {
    for i in {1..240}; do if "$@"; then return; fi; sleep .1; done
    echo "timeout waiting for $*" >&2
    exit 1
}
trap 'jobs -pr | xargs -r kill' EXIT

# 1. Version CLI & dashboard CLI checks.
test "$("$bin" version)" = "silphroad $v_new (protocol 1)"
test "$("$bin" --version)" = "silphroad $v_new (protocol 1)"
test "$("$bin" -V)" = "silphroad $v_new (protocol 1)"
test "$("$bin" version --short)" = "$v_new"
test "$("$old_bin" version --short)" = "$v_old"
test "$("$api" --version)" = "silphroad-dashboard $v_new (protocol 1)"
test "$("$api" -V)" = "silphroad-dashboard $v_new (protocol 1)"
test "$("$api" version)" = "silphroad-dashboard $v_new (protocol 1)"

# 2. Start hub (v_new) + dashboard (v_new) + client (0.0.9+1111111) and verify MSG_VERSION sync.
"$bin" road init 42 all
"$bin" genkey > /opt/hub.key
pub=$("$bin" pubkey < /opt/hub.key)
hub=192.0.2.1:51800
"$bin" hub 0.0.0.0:51800 < /opt/hub.key &
"$bin" genkey > /opt/admin.key
"$api" https://road.example.com "$hub" "$pub" < /opt/admin.key > /opt/listen &
wait_for grep -q Listening /opt/listen

csrf=$(/opt/curl.real -qfsS -D /opt/login.hdr -H 'Content-Type: application/json' \
    -d "{\"username\":\"admin\",\"password\":\"$(cat /opt/admin.key)\"}" \
    http://127.0.0.1:8080/api/login | sed -n 's/.*"csrf":"\([^"]*\)".*/\1/p')
cookie=$(sed -n 's/^Set-Cookie: \([^;]*\);.*/\1/p' /opt/login.hdr | tr -d '\r')
api_get() { /opt/curl.real -qfsS -H "Cookie: $cookie" "http://127.0.0.1:8080/api/$1"; }

mkdir -m 700 /var/lib/silphroad
"$old_bin" genkey > /var/lib/silphroad/node.key
chmod 600 /var/lib/silphroad/node.key
node_pub=$("$old_bin" pubkey < /var/lib/silphroad/node.key)
read -r _ road_id road_ver slot < <("$old_bin" request "$hub" "$pub" workstation < /var/lib/silphroad/node.key)
test "$road_id" = 42 && test "$slot" = 0
"$bin" approve workstation <<<yes
printf '%s %s %s\n' jumpgate "$pub" workstation > /var/lib/silphroad/identity
printf '%s %s %s\n' 42 "$road_ver" 0 > /var/lib/silphroad/assignment
touch /run/enabled
mkdir -m 755 /run/silphroad-client
(cd /run/silphroad-client && exec "$old_bin" service "$hub" "$pub" 42 "$road_ver" 0 < /var/lib/silphroad/node.key) &
client=$!

wait_for test -f /run/silphroad-client/version.info
wait_for grep -Fxq "client $v_old 1" /run/silphroad-client/version.info
wait_for grep -Fxq "hub $v_new 1" /run/silphroad-client/version.info
wait_for grep -Fxq "hub $v_new 1" /opt/.versions
wait_for grep -Fxq "0 $v_old 1" /opt/.versions

"$bin" devices | grep -F workstation | grep -Fq "$v_old"
old_status=$("$old_bin" status)
printf '%s\n' "$old_status" | grep -Fq "Version: $v_old"
printf '%s\n' "$old_status" | grep -Fq "Hub: Connected ($v_new)"
printf '%s\n' "$old_status" | grep -Fq 'differs from client'

new_status=$("$bin" status)
printf '%s\n' "$new_status" | grep -Fq "service running $v_old — run silphroad reup"

road_json=$(api_get road)
printf '%s\n' "$road_json" | grep -Fq "\"hub_version\":\"$v_new\""
printf '%s\n' "$road_json" | grep -Fq "\"version\":\"$v_old\""

# Stop old client daemon while testing updates & restarts cleanly.
kill "$client"
wait "$client" || test $? = 143

# 3. Install silphroad-old for operator `nobody` and start real operator control socket.
"$old_bin" install nobody
socket_unit=/etc/systemd/system/silphroad-control.socket
sock=$(sed -n 's/^ListenStream=//p' "$socket_unit")
operator=$(sed -n 's/^SocketUser=//p' "$socket_unit")
handler=$(sed -n 's/^ExecStart=//p' /etc/systemd/system/silphroad-control@.service)
systemd-socket-activate --accept --inetd -l "$sock" $handler 2>/opt/socket.log &
sock_pid=$!
wait_for test -S "$sock"
chown "$operator" "$sock"
chmod 600 "$sock"

cp "$old_bin" /var/lib/silphroad/silphroad
chmod 700 /var/lib/silphroad/silphroad
cat > /etc/systemd/system/silphroad-client.service <<EOF
[Unit]
Description=Silph Road client
[Service]
ExecStart=/var/lib/silphroad/silphroad client $hub $pub 42 $road_ver 0
StandardInput=file:/var/lib/silphroad/node.key
[Install]
WantedBy=multi-user.target
EOF
chmod 644 /etc/systemd/system/silphroad-client.service
touch /run/enabled

# 4. update --set-url / --clear-url / --check validation.
for bad_url in '' 'http://road.example.com' 'https://road.example.com/path' 'https://road.example.com:443' 'https://BAD'; do
    reject /usr/local/bin/silphroad update --set-url "$bad_url"
done
/usr/local/bin/silphroad update --set-url https://road.example.com
test -f /var/lib/silphroad/update-url && test ! -L /var/lib/silphroad/update-url
test "$(stat -c '%u:%a' /var/lib/silphroad/update-url)" = 0:600
test "$(cat /var/lib/silphroad/update-url)" = 'https://road.example.com'

check_out=$(/usr/local/bin/silphroad update --check)
printf '%s\n' "$check_out" | grep -Fq "CLI: $v_old"
printf '%s\n' "$check_out" | grep -Fq "Available: $v_new"
printf '%s\n' "$check_out" | grep -Fq 'Update available'

# Root update --check with explicit origin checks the installed binary, and rejects local paths without executing them.
root_explicit_check=$("$bin" update --check https://road.example.com)
printf '%s\n' "$root_explicit_check" | grep -Fq "CLI: $v_old"
printf '%s\n' "$root_explicit_check" | grep -Fq 'Update available'
printf '#!/bin/sh\ntouch /run/check-executed\necho 0.9.9\n' > /opt/check-trap
chmod 755 /opt/check-trap
reject /usr/local/bin/silphroad update --check /opt/check-trap
test ! -e /run/check-executed

# Operator no-arg update --check works via the control socket and reads root-pinned update-url.
op_sock_check=$(setpriv --reuid="$operator" /usr/local/bin/silphroad update --check)
printf '%s\n' "$op_sock_check" | grep -Fq "CLI: $v_old"
printf '%s\n' "$op_sock_check" | grep -Fq "Available: $v_new"

op_check=$(setpriv --reuid="$operator" /usr/local/bin/silphroad update --check https://road.example.com)
printf '%s\n' "$op_check" | grep -Fq "Available: $v_new"

# A misconfigured 0666 socket must still fail closed for an unauthorized UID (no silent local fallback).
chmod 666 "$sock"
reject setpriv --reuid=1001 /usr/local/bin/silphroad update --check
chmod 600 "$sock"

# Reject non-0600 or symlinked update-url.
chmod 644 /var/lib/silphroad/update-url
reject /usr/local/bin/silphroad update
chmod 600 /var/lib/silphroad/update-url
mv /var/lib/silphroad/update-url /opt/real-update-url
ln -s /opt/real-update-url /var/lib/silphroad/update-url
reject /usr/local/bin/silphroad update
rm -f /var/lib/silphroad/update-url
mv /opt/real-update-url /var/lib/silphroad/update-url
chmod 600 /var/lib/silphroad/update-url

# 5. Reject corrupt/wrong-arch/symlink/bad-sha/bad-version updates without altering installed binaries.
printf 'not an elf\n' > /opt/bad-text
chmod 755 /opt/bad-text
if [ "$UPDATE_ARCH" = x86_64 ]; then
    printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\267\000' > /opt/bad-arch
else
    printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000' > /opt/bad-arch
fi
dd if=/dev/zero bs=1 count=44 >> /opt/bad-arch 2>/dev/null
chmod 755 /opt/bad-arch
printf '#!/bin/sh\nexit 1\n' > /opt/bad-exec
chmod 755 /opt/bad-exec
ln -sf "$bin" /opt/link-bin

reject /usr/local/bin/silphroad update /opt/bad-text
reject /usr/local/bin/silphroad update /opt/bad-arch
reject /usr/local/bin/silphroad update /opt/bad-exec
reject /usr/local/bin/silphroad update /opt/link-bin
reject /usr/local/bin/silphroad update https://bad-sha.example.com
reject /usr/local/bin/silphroad update https://bad-ver.example.com

cmp -s "$old_bin" /usr/local/bin/silphroad
cmp -s "$old_bin" /var/lib/silphroad/silphroad

# 6. Operator privilege boundary & operator-initiated update via pinned update-url.
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update "$bin"
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update https://road.example.com
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update --set-url https://evil.example.com
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update --clear-url
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update --github
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update --force
reject setpriv --reuid=1001 /usr/local/bin/silphroad update
reject setpriv --reuid=1001 /usr/local/bin/silphroad update --check

# Mid-update restart failure must roll back both /usr/local/bin/silphroad and /var/lib/silphroad/silphroad.
touch /run/fail-client-restart
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update
rm -f /run/fail-client-restart
cmp -s "$old_bin" /usr/local/bin/silphroad
cmp -s "$old_bin" /var/lib/silphroad/silphroad

rm -f /run/restarted /run/systemctl.log
op_upd_out=$(setpriv --reuid="$operator" /usr/local/bin/silphroad update)
printf '%s\n' "$op_upd_out" | grep -Fq 'Note: a silphroad hub process is running'
printf '%s\n' "$op_upd_out" | grep -Fq "Updated Silph Road: $v_old -> $v_new"
cmp -s "$bin" /usr/local/bin/silphroad
cmp -s "$bin" /var/lib/silphroad/silphroad
test "$(stat -c '%u:%a' /usr/local/bin/silphroad)" = 0:755
test "$(stat -c '%u:%a' /var/lib/silphroad/silphroad)" = 0:700
test -e /run/restarted
grep -Fq 'restart silphroad-client.service' /run/systemctl.log

# Once version.info matches v_new, re-running update reports Already up to date, and --force overrides it.
printf 'client %s 1\nhub %s 1\n' "$v_new" "$v_new" > /run/silphroad-client/version.info
setpriv --reuid="$operator" /usr/local/bin/silphroad update | grep -Fq 'Already up to date'
rm -f /run/restarted
/usr/local/bin/silphroad update --force "$bin" | grep -Fq "Updated Silph Road: $v_new -> $v_new"
test -e /run/restarted

# 7. Root local binary swap (rollback & upgrade) and pure invitation-based /opt/silphroad update.
rm -f /run/restarted /run/systemctl.log
/usr/local/bin/silphroad update "$old_bin"
cmp -s "$old_bin" /usr/local/bin/silphroad
cmp -s "$old_bin" /var/lib/silphroad/silphroad
test -e /run/restarted

rm -f /run/restarted /run/systemctl.log
/usr/local/bin/silphroad update "$bin"
cmp -s "$bin" /usr/local/bin/silphroad
cmp -s "$bin" /var/lib/silphroad/silphroad
test -e /run/restarted

# Clear pinned URL and verify no-arg update fails with a clear message and re-install preserves clear-url.
/usr/local/bin/silphroad update --clear-url
test ! -e /var/lib/silphroad/update-url
reject /usr/local/bin/silphroad update
"$bin" install nobody
test ! -e /var/lib/silphroad/update-url
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update
setpriv --reuid="$operator" /usr/local/bin/silphroad update --check | grep -Fq 'Source: none'

# Root --set-url --github pins GitHub Releases; operator cannot set it; re-install preserves custom URL.
reject setpriv --reuid="$operator" /usr/local/bin/silphroad update --set-url --github
/usr/local/bin/silphroad update --set-url --github
test "$(stat -c '%u:%a' /var/lib/silphroad/update-url)" = 0:600
test "$(cat /var/lib/silphroad/update-url)" = github
/usr/local/bin/silphroad update --set-url https://road.example.com
"$bin" install nobody
test "$(cat /var/lib/silphroad/update-url)" = 'https://road.example.com'

# 8. Fresh CLI install remembers GitHub as default update source and enables argument-free operator update & check.
kill "$sock_pid"
wait "$sock_pid" || test $? = 143
reset_cli() {
    rm -rf /var/lib/silphroad /run/silphroad-client
    rm -f /usr/local/bin/silphroad "$sock" "$socket_unit" \
        /etc/systemd/system/silphroad-control@.service /etc/systemd/system/silphroad-client.service
}
reset_cli

"$old_bin" install nobody
test -d /var/lib/silphroad && test ! -L /var/lib/silphroad
test "$(stat -c '%u:%a' /var/lib/silphroad)" = 0:700
test -f /var/lib/silphroad/update-url && test ! -L /var/lib/silphroad/update-url
test "$(stat -c '%u:%a' /var/lib/silphroad/update-url)" = 0:600
test "$(cat /var/lib/silphroad/update-url)" = github

handler=$(sed -n 's/^ExecStart=//p' /etc/systemd/system/silphroad-control@.service)
systemd-socket-activate --accept --inetd -l "$sock" $handler 2>/opt/socket.log &
sock_pid=$!
wait_for test -S "$sock"
chown "$operator" "$sock"
chmod 600 "$sock"

# Before registration, down/logout must fail without wiping update-url.
reject setpriv --reuid="$operator" /usr/local/bin/silphroad down
reject setpriv --reuid="$operator" /usr/local/bin/silphroad logout
test "$(cat /var/lib/silphroad/update-url)" = github

# Operator argument-free update --check and update work securely against GitHub Releases.
gh_check=$(setpriv --reuid="$operator" /usr/local/bin/silphroad update --check)
printf '%s\n' "$gh_check" | grep -Fq "CLI: $v_old"
printf '%s\n' "$gh_check" | grep -Fq "Available: $v_new (GitHub)"
printf '%s\n' "$gh_check" | grep -Fq 'Update available'
reject setpriv --reuid=1001 /usr/local/bin/silphroad update --check
reject setpriv --reuid=1001 /usr/local/bin/silphroad update

gh_upd=$(setpriv --reuid="$operator" /usr/local/bin/silphroad update)
printf '%s\n' "$gh_upd" | grep -Fq "Updated Silph Road: $v_old -> $v_new"
cmp -s "$bin" /usr/local/bin/silphroad
test "$(stat -c '%u:%a' /usr/local/bin/silphroad)" = 0:755
setpriv --reuid="$operator" /usr/local/bin/silphroad update | grep -Fq 'Already up to date'

# Pre-install --clear-url on a clean host is preserved by subsequent install.
kill "$sock_pid"
wait "$sock_pid" || test $? = 143
reset_cli
"$bin" update --clear-url
test ! -e /var/lib/silphroad/update-url
"$bin" install nobody
test ! -e /var/lib/silphroad/update-url
reject /usr/local/bin/silphroad update

# 9. Dashboard /opt/silphroad install is preserved when CLI install runs afterward.
reset_cli
mkdir -m 700 /opt/silphroad
cp "$old_bin" /opt/silphroad/silphroad
chmod 700 /opt/silphroad/silphroad
printf 'https://road.example.com\n' > /opt/silphroad/update-url
chmod 600 /opt/silphroad/update-url
cat > /etc/systemd/system/silphroad-mesh.service <<EOF
[Unit]
Description=Silph Road mesh client
[Service]
ExecStart=/opt/silphroad/silphroad client $hub $pub 42 $road_ver 0
StandardInput=file:/opt/silphroad/node.key
[Install]
WantedBy=multi-user.target
EOF
chmod 644 /etc/systemd/system/silphroad-mesh.service
touch /run/mesh-enabled

# Installing CLI alongside dashboard must not shadow /opt/silphroad/update-url with GitHub.
"$old_bin" install nobody
test ! -e /var/lib/silphroad/update-url
handler=$(sed -n 's/^ExecStart=//p' /etc/systemd/system/silphroad-control@.service)
systemd-socket-activate --accept --inetd -l "$sock" $handler 2>/opt/socket.log &
sock_pid=$!
wait_for test -S "$sock"
chown "$operator" "$sock"
chmod 600 "$sock"
dash_check=$(setpriv --reuid="$operator" /usr/local/bin/silphroad update --check)
printf '%s\n' "$dash_check" | grep -Fq "Available: $v_new (https://road.example.com)"
kill "$sock_pid"
wait "$sock_pid" || test $? = 143

# Pure invitation-based /opt/silphroad/silphroad + update-url + silphroad-mesh.service update.
reset_cli
rm -f /run/mesh-restarted /run/systemctl.log
mesh_upd_out=$(/opt/silphroad/silphroad update)
printf '%s\n' "$mesh_upd_out" | grep -Fq "Updated Silph Road: $v_old -> $v_new"
cmp -s "$bin" /opt/silphroad/silphroad
test "$(stat -c '%u:%a' /opt/silphroad/silphroad)" = 0:700
test -e /run/mesh-restarted
grep -Fq 'restart silphroad-mesh.service' /run/systemctl.log

echo 'PASS: versioning, MSG_VERSION sync, dashboard telemetry, update validation, rollback safety, operator boundary, GitHub default install, local/mesh updates and release artifacts'
ISOLATED
)"
