#!/bin/sh
set -eu
umask 077
unset CDPATH
repo=$(cd -- "$(dirname -- "$0")" && pwd)
bin=$repo/build/silphroad
tmp=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
dir=$(mktemp -d "$tmp/silphroad-preview.XXXXXX")
pid=
hub_pid=
cleanup() {
    trap '' INT TERM HUP
    for p in "$pid" "$hub_pid"; do
        if [ -n "$p" ]; then
            kill "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        fi
    done
    rm -rf -- "$dir"
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP
cd "$dir"

road() { "$bin" road "$@"; }
road init 42 all >/dev/null
"$bin" genkey > hub.key
hub_key=$("$bin" pubkey < hub.key)

hub_port=
for candidate in 51891 51892 51893 51894 51895; do
    "$bin" hub "127.0.0.1:$candidate" < hub.key >/dev/null 2>&1 &
    hub_pid=$!
    tries=0
    while [ "$tries" -lt 20 ]; do
        if [ -f .presence ]; then
            hub_port=$candidate
            break
        fi
        if ! kill -0 "$hub_pid" 2>/dev/null; then
            wait "$hub_pid" 2>/dev/null || true
            hub_pid=
            break
        fi
        sleep 0.1
        tries=$((tries + 1))
    done
    if [ -n "$hub_port" ]; then break; fi
    if [ -n "$hub_pid" ]; then
        kill "$hub_pid" 2>/dev/null || true
        wait "$hub_pid" 2>/dev/null || true
        hub_pid=
    fi
done
if [ -z "$hub_port" ]; then
    echo "cannot start local preview hub" >&2
    exit 1
fi

slot=0
pending_key=
for name in jumpgate workstation macbook-pro field-laptop; do
    "$bin" genkey > node.key
    key=$("$bin" pubkey < node.key)
    "$bin" request "127.0.0.1:$hub_port" "$hub_key" "$name" < node.key >/dev/null
    if [ "$name" != "field-laptop" ]; then
        road approve "$slot" "$key"
    else
        pending_key=$key
    fi
    slot=$((slot + 1))
done
rm -f node.key hub.key

"$bin" genkey > admin.password
printf 'Silph Road preview (local loopback hub on 127.0.0.1:%s). Ctrl-C to stop.\nPending device field-laptop: %s\nUsername: admin\nPassword: ' "$hub_port" "$pending_key"
cat admin.password
"$repo/build/dashboard" --preview "127.0.0.1:$hub_port" "$hub_key" 0 < admin.password &
pid=$!
status=0
wait "$pid" || status=$?
pid=
exit "$status"
