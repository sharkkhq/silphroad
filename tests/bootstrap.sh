#!/bin/bash
set -euo pipefail
export BOOTSTRAP_REPO=$(cd "$(dirname "$0")/.." && pwd)
exec unshare --map-auto -Urnm --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
repo=$BOOTSTRAP_REPO
test -r "$repo/scripts/install.sh"
mount -t tmpfs tmpfs /opt
mount -t tmpfs tmpfs /usr/local/bin
cat > /opt/passwd <<'PASSWD'
root:x:0:0:root:/root:/bin/sh
boot:x:42001:42001:Boot:/opt/home:/bin/sh
PASSWD
cat > /opt/group <<'GROUP'
root:x:0:
tty:x:5:
boot:x:42001:
GROUP
mount --bind /opt/passwd /etc/passwd
mount --bind /opt/group /etc/group
mkdir -p /opt/home /opt/bin
chown 42001:42001 /opt/home
cp "$repo/scripts/install.sh" /opt/installer.sh
chmod 644 /opt/installer.sh
export HOME=/opt/home
export PATH=/opt/bin:/usr/bin:/bin
export EVENT_LOG=/opt/home/events.log
export DIGEST=$(printf asset | sha256sum | cut -d' ' -f1)
touch "$EVENT_LOG"
chown 42001:42001 "$EVENT_LOG"
cat > /opt/bin/uname <<'UNAME'
#!/bin/sh
echo 'Linux x86_64'
UNAME
cat > /opt/bin/curl <<'CURL'
#!/bin/sh
out= url=
while [ "$#" -gt 0 ]; do
    case $1 in
        -o) out=$2; shift 2 ;;
        http*) url=$1; shift ;;
        *) shift ;;
    esac
done
printf 'curl %s\n' "$url" >> "$EVENT_LOG"
case $url in
    */SHA256SUMS) printf '%s  silphroad-linux-x86_64\n' "$DIGEST" > "$out" ;;
    */silphroad-linux-x86_64) printf asset > "$out" ;;
    *) exit 1 ;;
esac
CURL
cat > /opt/bin/sudo <<'SUDO'
#!/bin/sh
printf 'sudo uid=%s args=%s\n' "$(id -u)" "$*" >> "$EVENT_LOG"
test "$#" = 2 && test "$2" = install && test -x "$1"
SUDO
cat > /opt/bin/systemctl <<'SYSTEMCTL'
#!/bin/sh
exit 0
SYSTEMCTL
cat > /usr/local/bin/silphroad <<'CLIENT'
#!/bin/sh
tty=no
[ -t 0 ] && tty=yes
IFS= read -r answer || answer=EOF
printf 'up uid=%s args=%s tty=%s input=%s\n' "$(id -u)" "$*" "$tty" "$answer" >> "$EVENT_LOG"
[ "$tty" = yes ] || exit 3
[ "$*" = "up ${EXPECT_HUB-}" ] || exit 4
[ "$answer" = "${EXPECT_ANSWER-yes}" ] || exit 5
exit "${UP_EXIT:-0}"
CLIENT
chmod +x /opt/bin/* /usr/local/bin/silphroad

reset_log() {
    : > "$EVENT_LOG"
    chown 42001:42001 "$EVENT_LOG"
    rm -f /opt/tty.out /opt/out /opt/err
}
check_clean() {
    if ls -A "$HOME" | grep -q '^\.silphroad-install\.'; then
        echo "installer left temporary files in $HOME" >&2
        exit 1
    fi
}
fail() { echo "FAIL: $*" >&2; exit 1; }

run_tty() {
    hub=$1 input=$2 answer=${3-$2}
    reset_log
    export EXPECT_HUB=$hub EXPECT_ANSWER=$answer
    printf '%s\n' "$input" | script --echo never -qefc "/usr/bin/setpriv --reuid=42001 --regid=42001 --clear-groups /bin/sh -s -- $hub < /opt/installer.sh" /dev/null > /opt/tty.out 2>&1
}

# No hub keeps the original install-only flow and needs no terminal.
reset_log
if ! setsid -w /usr/bin/setpriv --reuid=42001 --regid=42001 --clear-groups /bin/sh -s < /opt/installer.sh > /opt/out 2> /opt/err; then
    cat /opt/err >&2
    fail 'plain install failed'
fi
grep -Fq 'Join your Road with: silphroad up' /opt/out || fail 'missing join hint'
test "$(grep -c '^curl ' "$EVENT_LOG")" = 2 || fail 'expected two downloads'
grep -Eq '^sudo uid=42001 args=/opt/home/\.silphroad-install\.[A-Za-z0-9]+/silphroad-linux-x86_64 install$' "$EVENT_LOG" || fail 'missing operator sudo install'
if grep -q '^up ' "$EVENT_LOG"; then fail 'unexpected up without hub'; fi
check_clean

# A supplied hub installs first, then verifies and enrolls interactively on the terminal.
run_tty road.example.com yes
grep -Fq 'up uid=42001 args=up road.example.com tty=yes input=yes' "$EVENT_LOG" || fail 'hub prompt did not use /dev/tty as operator'
sudo_line=$(grep -n '^sudo ' "$EVENT_LOG" | cut -d: -f1)
up_line=$(grep -n '^up ' "$EVENT_LOG" | cut -d: -f1)
test -n "$sudo_line" && test -n "$up_line" && test "$sudo_line" -lt "$up_line" || fail 'up ran before install'
test "$(grep -c '^sudo ' "$EVENT_LOG")" = 1 || fail 'unexpected sudo use'
if grep -Fq 'Join your Road with:' /opt/tty.out; then fail 'hub run printed install-only hint'; fi
check_clean

run_tty 192.0.2.1:51800 yes
grep -Fq 'up uid=42001 args=up 192.0.2.1:51800 tty=yes input=yes' "$EVENT_LOG" || fail 'numeric hub with port failed'
check_clean

run_tty road.example.com:51800 yes
grep -Fq 'up uid=42001 args=up road.example.com:51800 tty=yes input=yes' "$EVENT_LOG" || fail 'hostname hub with port failed'
check_clean

# Rejecting the key fails enrollment, reports it, and propagates a failure status.
export UP_EXIT=1
if run_tty road.example.com no; then fail 'rejected hub key succeeded'; fi
unset UP_EXIT
grep -Fq 'up uid=42001 args=up road.example.com tty=yes input=no' "$EVENT_LOG" || fail 'rejection did not reach up'
grep -Fq 'enrollment did not finish' /opt/tty.out || fail 'missing retry message'
check_clean

# Invalid hub arguments fail before download or sudo.
expect_early() {
    msg=$1
    shift
    reset_log
    if setsid -w /usr/bin/setpriv --reuid=42001 --regid=42001 --clear-groups /bin/sh -s -- "$@" < /opt/installer.sh > /opt/out 2> /opt/err; then
        fail "unexpected success: $*"
    fi
    grep -Fq -- "$msg" /opt/err || { cat /opt/err >&2; fail "missing error: $msg"; }
    if test -s "$EVENT_LOG"; then fail "download or sudo ran for invalid hub: $*"; fi
    check_clean
}
expect_early 'Usage: install.sh [HUB]' road.example.com extra
expect_early 'Invalid hub address' ''
expect_early 'Invalid hub address' 'bad hub'
expect_early 'Invalid hub address' '-options'
expect_early 'Invalid hub address' '.example.com'
expect_early 'Invalid hub address' 'road..example.com'
expect_early 'Invalid hub address' 'road.example.com.'
expect_early 'Invalid hub address' '.road.example.com'
expect_early 'Invalid hub address' $'road.example.com\nid'
expect_early 'Invalid hub address' '192.0.2'
expect_early 'Invalid hub address' '192.0.2.300'
expect_early 'Invalid hub port' 'road.example.com:0'
expect_early 'Invalid hub port' 'road.example.com:65536'
expect_early 'Invalid hub port' 'road.example.com:80:90'

# Without a controlling terminal the hub flow cannot verify a key; fail before changes.
reset_log
if setsid -w /usr/bin/setpriv --reuid=42001 --regid=42001 --clear-groups /bin/sh -s -- road.example.com < /opt/installer.sh > /opt/out 2> /opt/err; then
    fail 'hub install succeeded without a terminal'
fi
grep -Fq 'terminal is required' /opt/err || fail 'missing terminal error'
if test -s "$EVENT_LOG"; then fail 'download or sudo ran without a terminal'; fi
check_clean

# Hostname hubs need getent from the start.
reset_log
if setsid -w /usr/bin/setpriv --reuid=42001 --regid=42001 --clear-groups /usr/bin/env PATH=/opt/bin /bin/sh -s -- road.example.com < /opt/installer.sh > /opt/out 2> /opt/err; then
    fail 'hub install succeeded without getent'
fi
grep -Fq 'Missing required command: getent' /opt/err || fail 'missing getent error'
if test -s "$EVENT_LOG"; then fail 'download or sudo ran without getent'; fi
check_clean

echo 'PASS: bootstrap hub install, /dev/tty verification, operator identity and early validation'
ISOLATED
)"
