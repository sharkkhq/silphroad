#!/bin/bash
set -euo pipefail
exec unshare -Urnmupf --mount-proc --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
bin=$PWD/build/silphroad
for dir in /run /var/lib /opt /etc/systemd/system /usr/local/bin; do mount -t tmpfs tmpfs "$dir"; done
cd /opt
cp /etc/passwd /opt/passwd
cp /etc/group /opt/group
cat >> /opt/passwd <<'EOF'
silphop:x:42001:42001:Silph Operator:/home/silphop:/bin/sh
silphop2:x:42002:42002:Silph Operator 2:/home/silphop2:/bin/sh
EOF
cat >> /opt/group <<'EOF'
silphop:x:42001:
silphop2:x:42002:
EOF
mount --bind /opt/passwd /etc/passwd
mount --bind /opt/group /etc/group
test "$(id -u silphop)" = 42001
test "$(id -u silphop2)" = 42002
cat > systemctl <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> /run/systemctl.log
case $1 in
    list-units) exit 0;;
    daemon-reload) touch /run/reloaded;;
    enable)
        case $* in
            'enable --now silphroad-control.socket'|'enable silphroad-control.socket') touch /run/enabled;;
            *) exit 1;;
        esac;;
    stop) test "$*" = 'stop silphroad-control.socket silphroad-control@*.service' && touch /run/stopped;;
    is-active|is-enabled) test -e /run/enabled;;
    *) exit 1;;
esac
EOF
chmod +x systemctl
mount --bind /opt/systemctl /usr/bin/systemctl
reject() { if "$@" >/dev/null 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi; }
installed=/usr/local/bin/silphroad
socket=/etc/systemd/system/silphroad-control.socket
service=/etc/systemd/system/silphroad-control@.service
verify_install() {
    uid=$1
    test -f "$installed" && test ! -L "$installed"
    test "$(stat -c '%u:%a' "$installed")" = 0:755
    cmp -s "$bin" "$installed"
    test -f "$socket" && test ! -L "$socket"
    test "$(stat -c '%u:%a' "$socket")" = 0:644
    grep -Fxq 'ListenStream=/run/silphroad-control.sock' "$socket"
    grep -Fxq "SocketUser=$uid" "$socket"
    ! grep -Eq '^SocketUser=.*[^0-9]' "$socket"
    grep -Fxq 'SocketMode=0600' "$socket"
    grep -Fxq 'Accept=yes' "$socket"
    test -f "$service" && test ! -L "$service"
    test "$(stat -c '%u:%a' "$service")" = 0:644
    grep -Fxq "ExecStart=/usr/local/bin/silphroad control $uid" "$service"
    grep -Fxq 'PartOf=silphroad-control.socket' "$service"
    grep -Fxq 'StandardInput=socket' "$service"
    grep -Fxq 'StandardOutput=socket' "$service"
    systemd-analyze verify "$socket" "$service"
    test -e /run/reloaded
    test -e /run/enabled
}
# Non-root invocation must be rejected.
reject unshare -U env SUDO_USER=silphop "$bin" install
reject unshare -U "$bin" install silphop
# Missing, root, unknown, and extra operators must be rejected without modifying the system.
reject env -u SUDO_USER "$bin" install
reject env SUDO_USER= "$bin" install
reject env SUDO_USER=root "$bin" install
reject env -u SUDO_USER "$bin" install root
reject env SUDO_USER=silphop "$bin" install root
reject env -u SUDO_USER "$bin" install 0
reject env SUDO_USER=nosuchuser "$bin" install
reject env -u SUDO_USER "$bin" install nosuchuser
reject env SUDO_USER=silphop "$bin" install nosuchuser
reject env -u SUDO_USER "$bin" install silphop silphop2
test ! -e "$installed"
test ! -e "$socket"
test ! -e "$service"
test ! -e /run/enabled
test ! -e /run/stopped
# Default operator from SUDO_USER.
SUDO_USER=silphop "$bin" install
test -e /run/enabled
verify_install 42001
# Explicit OPERATOR overrides SUDO_USER and updates SocketUser.
rm -f /run/reloaded /run/enabled /run/stopped /run/systemctl.log
SUDO_USER=silphop "$bin" install silphop2
verify_install 42002
test -e /run/stopped
! grep -Fq 'SocketUser=42001' "$socket"
# Explicit OPERATOR without SUDO_USER.
rm -f /run/reloaded /run/enabled /run/stopped /run/systemctl.log
env -u SUDO_USER "$bin" install silphop
verify_install 42001
! grep -Fq 'SocketUser=42002' "$socket"
echo 'PASS: operator install, validation, binary placement and systemd socket/service units'
ISOLATED
)"
