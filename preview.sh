#!/bin/sh
set -eu
umask 077
unset CDPATH
repo=$(cd -- "$(dirname -- "$0")" && pwd)
bin=$repo/build/silphroad
tmp=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
dir=$(mktemp -d "$tmp/silphroad-preview.XXXXXX")
pid=
cleanup() {
    trap '' INT TERM HUP
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf -- "$dir"
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP
cd "$dir"

road() { "$bin" road "$@"; }
public_key() {
    "$bin" genkey > private.key
    "$bin" pubkey < private.key
}
road init 42 >/dev/null
hub_key=$(public_key)
for slot in 0 1 2; do
    key=$(public_key)
    road invite "$slot" > invitation
    road enroll "$slot" "$key" "192.0.2.1$slot:51820" < invitation
    if [ "$slot" != 2 ]; then road approve "$slot" "$key"; fi
done
road grant 0 1
road grant 1 0
rm private.key invitation

"$bin" genkey > admin.password
printf 'Silph Road preview (sample data only, no hub). Ctrl-C to stop.\nDevice 3 awaiting approval: %s\nUsername: admin\nPassword: ' "$key"
cat admin.password
"$repo/build/dashboard" --preview 127.0.0.1:51800 "$hub_key" 0 < admin.password &
pid=$!
status=0
wait "$pid" || status=$?
pid=
exit "$status"
