#!/bin/sh
set -eu
umask 077
bin=$PWD/build/silphroad
dir=$(mktemp -d)
cd "$dir"
trap 'rm -f out err a.key b.key old current a.map road.db .road.db.new; rmdir "$dir"' EXIT
road() { "$bin" road "$@"; }
reject() {
	if "$@" >out 2>err; then echo "unexpected success: $1 $2" >&2; exit 1; fi
	test -s err
	test ! -s out
}
invalid_map() {
	reject timeout 2 "$bin" managed sr0 invalid-bind "$1" "$2" "$3" < "$4"
	grep -qx 'invalid, stale or unauthorized Road map' err
}

reject road init 0
road init 42
reject road init 43
test "$(road version)" = 1
printf interrupted > .road.db.new
road invite 0 > old
road invite 0 > current
test ! -e .road.db.new
"$bin" genkey > a.key
"$bin" genkey > b.key
a=$("$bin" pubkey < a.key)
b=$("$bin" pubkey < b.key)
reject road enroll 0 "$a" 192.0.2.1:51820 < old
road enroll 0 "$a" 192.0.2.1:51820 < current
reject road enroll 0 "$a" 192.0.2.1:51820 < current
# Give the reader time to start before the producer takes the directory lock.
( sleep .1; timeout 3 "$bin" road invite 1 ) | "$bin" road enroll 1 "$b" 192.0.2.2:51820
reject road approve 0 "$b"
road approve 0 "$a" & first=$!
road approve 1 "$b" & second=$!
wait "$first"
wait "$second"
test "$(road version)" = 8
reject road map 0 60
road grant 0
reject road map 1 60
reject road map 0 0
reject road map 0 18446744073709551615
road map 0 60 > a.map
test "$(road version)" = 9
invalid_map 43 9 a.map a.key
invalid_map 42 10 a.map a.key
invalid_map 42 9 a.map b.key
# A valid map must reach bind parsing without needing a real interface.
reject "$bin" managed sr0 invalid-bind 42 9 a.map < a.key
grep -qx 'invalid UDP bind address' err
printf x >> a.map
invalid_map 42 9 a.map a.key
road revoke 0
reject road map 0 60
printf '\000' | dd of=road.db bs=1 seek=8 conv=notrunc status=none
reject road version
reject road init 42
echo 'PASS: Road persistence, enrollment, grants and map isolation'
