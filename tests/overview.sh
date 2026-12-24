#!/bin/bash
set -euo pipefail
bin=$PWD/build/silphroad
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

"$bin" --help > help
grep -Fq 'status [--watch]' help
grep -Fq 'logs [--follow] [--since TIME]' help

cat > journalctl <<'EOF'
#!/bin/sh
id -u
printf '%s\n' "$@"
exit 17
EOF
chmod +x journalctl
export PATH="$tmp:$PATH"
check_logs() {
    local result=0
    "$bin" logs "$@" > actual || result=$?
    test "$result" = 17
    diff -u expected actual
}
printf '%s\n' "$(id -u)" --no-pager -u silphroad-client.service -u silphroad-mesh.service > expected
check_logs
printf '%s\n' --follow >> expected
check_logs --follow
since='10 minutes ago; touch unexpected'
printf '%s\n' --since "$since" >> expected
check_logs --since "$since" --follow
check_logs --follow --since "$since"
test ! -e unexpected

reject() {
    if "$bin" "$@" > actual 2> error; then exit 1; fi
    test ! -s actual
    grep -q 'usage:' error
}
reject logs --since
reject logs --since ''
reject logs --since --follow
reject logs --follow --follow
reject logs --since today --since yesterday
reject logs --unit other
reject status --watch extra
reject status --unknown

if ! unshare -Urnm true 2>/dev/null; then
    echo 'Skipping isolated status checks: user namespaces unavailable' >&2
    exit 0
fi
unshare -Urnm --propagation private bash -euo pipefail -s -- "$bin" <<'EOF'
bin=$1
mount -t tmpfs tmpfs /run
mount -t tmpfs tmpfs /var/lib
mkdir /run/silphroad-client
printf 'Version: %s\nNot registered\n' "$("$bin" version --short)" > status
"$bin" status > actual
diff -u status actual
"$bin" > actual
{ cat status; echo 'Services: unavailable'; } > expected
diff -u expected actual
: > /run/silphroad-client/services
"$bin" > actual
grep -Fxq 'Services: none advertised' actual
printf '10.10.0.2 abra tcp 8080\n' > /run/silphroad-client/services
"$bin" services > services
diff -u /run/silphroad-client/services services
"$bin" > actual
{ cat status; echo 'Services:'; cat services; } > expected
diff -u expected actual
if command -v script >/dev/null; then
    TERM=xterm NO_COLOR= BIN="$bin" script -qc 'timeout 1 "$BIN" status --watch' /dev/null </dev/null > tty
    grep -Fq $'\033[2J\033[H' tty
fi
result=0
timeout -s INT 3 "$bin" status --watch > actual || result=$?
test "$result" = 124
{ cat status; echo; cat status; } > expected
diff -u expected actual
EOF
