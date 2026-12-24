#!/bin/sh
set -eu
umask 077
bin=$PWD/build/silphroad
dir=$(mktemp -d)
cd "$dir"
trap 'rm -rf "$dir"' EXIT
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
# A map that passes validation reaches bind parsing without a real interface.
bind_map() {
	reject "$bin" managed sr0 invalid-bind "$1" "$2" "$3" < "$4"
	grep -qx 'invalid UDP bind address' err
}
map_byte() { dd if="$1" bs=1 skip="$2" count=1 2>/dev/null | od -An -tu1 | tr -d ' \n'; }
map_addr() { dd if="$1" bs=1 skip="$2" count=4 2>/dev/null | od -An -tx1 | tr -d ' \n'; }
size() { wc -c < "$1" | tr -d ' '; }

# Two legacy slots: init, invitations, enrollment, approval, grants and maps.
reject road init 0
road init 42
reject road init 43
test "$(road version)" = 1
test "$(road status)" = "42 1
0
1"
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
road invite 1 > inv1
reject road enroll 1 "$a" 192.0.2.2:51820 < inv1
# Give the reader time to start before the producer takes the directory lock.
( sleep .1; timeout 3 "$bin" road invite 1 ) | road enroll 1 "$b" 192.0.2.2:51820
reject road approve 0 "$b"
road approve 0 "$a" & first=$!
road approve 1 "$b" & second=$!
wait "$first"
wait "$second"
test "$(road version)" = 9
reject road map 0 60
road grant 0
test "$(road status)" = "42 10
0 1 $a 192.0.2.1:51820 1
1 1 $b 192.0.2.2:51820"
reject road map 1 60
reject road map 0 0
reject road map 0 18446744073709551615
road map 0 60 > a.map
test "$(road version)" = 10
invalid_map 43 10 a.map a.key
invalid_map 42 11 a.map a.key
invalid_map 42 10 a.map b.key
bind_map 42 10 a.map a.key
printf x >> a.map
invalid_map 42 10 a.map a.key
# Slot arguments are bounded to 0..253 and repeated operations are rejected.
reject road grant 0
reject road grant 254
reject road grant 0 0
reject road grant 1 1
reject road revoke 1
reject road invite 254
reject road map 254 60 0
reject road enroll 254 "$a" 192.0.2.1:51820 < current
road revoke 0
reject road map 0 60
test "$(road version)" = 11
printf '\000' | dd of=road.db bs=1 seek=8 conv=notrunc status=none
reject road version
reject road init 42

# Multi-member Road: slots 5, 200 and 251 alongside the legacy pair.
mkdir "$dir/multi"
cd "$dir/multi"
road init 42
"$bin" genkey > c.key
"$bin" genkey > d.key
"$bin" genkey > e.key
c=$("$bin" pubkey < c.key)
d=$("$bin" pubkey < d.key)
e=$("$bin" pubkey < e.key)
road invite 200 > inv200
road enroll 200 "$d" 192.0.2.3:51820 < inv200
reject road enroll 200 "$d" 192.0.2.3:51820 < inv200
road approve 200 "$d"
# Slots past the legacy pair have no default peer.
reject road map 200 60
reject road grant 200
reject road revoke 200
reject road grant 200 200
reject road grant 200 2
reject road map 200 60 2
road invite 5 > inv5
road enroll 5 "$c" 192.0.2.4:51820 < inv5
road approve 5 "$c"
reject road map 5 60 200
reject road map 200 60 5
road grant 5 200
road map 5 60 200 > c5.map
vers=$(road version)
test "$(size c5.map)" = 160
test "$(map_byte c5.map 32)" = 0
test "$(map_addr c5.map 34)" = 0a0a0006
test "$(map_addr c5.map 54)" = 0a0a00c9
bind_map 42 "$vers" c5.map c.key
invalid_map 42 "$vers" c5.map d.key
road grant 200 5
road map 200 60 5 > d200.map
test "$(map_byte d200.map 32)" = 1
test "$(map_addr d200.map 34)" = 0a0a00c9
test "$(map_addr d200.map 54)" = 0a0a0006
vers=$(road version)
bind_map 42 "$vers" d200.map d.key
road revoke 5 200
reject road map 5 60 200
reject road revoke 5 200
road map 200 60 5 > d200.map
vers=$(road version)
bind_map 42 "$vers" d200.map d.key
# One public key may be enrolled once, in any slot.
road invite 9 > inv9
reject road enroll 9 "$c" 192.0.2.9:51820 < inv9
road invite 251 > inv251
road enroll 251 "$e" 192.0.2.5:51820 < inv251
road approve 251 "$e"
reject road map 251 60
road grant 251 5
vers=$(road version)
road map 251 60 5 > e251.map
test "$(map_byte e251.map 32)" = 1
test "$(map_addr e251.map 34)" = 0a0a00fc
test "$(map_addr e251.map 54)" = 0a0a0006
bind_map 42 "$vers" e251.map e.key
reject road map 251 60 200
reject road grant 251 254
reject road map 251 60 254

# A road.db written by the two-slot build still loads and is rewritten in the
# current layout on the next mutation.
mkdir "$dir/legacy"
cd "$dir/legacy"
{
	printf '\123\122\123\061\136\162\372\217\052\000\000\000\000\000\000\000\011\000\000\000\000\000\000\000\001\000'
	printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
	printf '\000\000\000\000\000\000\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\040\041\042\043\044'
	printf '\045\046\047\050\051\052\053\054\055\056\057\060\300\000\002\001\000\000\000\000\000\000\000\000\000\000'
	printf '\000\000\154\312\004\000\000\001\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
	printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\121\122\123\124\125\126\127\130\131\132'
	printf '\133\134\135\136\137\140\141\142\143\144\145\146\147\150\151\152\153\154\155\156\157\160\300\000\002\002'
	printf '\000\000\000\000\000\000\000\000\000\000\000\000\154\312\004\000\000\001\001\000\000\000\000\000\000\000'
} > road.db
test "$(size road.db)" = 208
# A legacy record with a bad checksum is refused instead of half-loaded.
cp road.db fixture.ok
printf '\000' | dd of=road.db bs=1 seek=58 conv=notrunc status=none
reject road version
reject road map 0 60
cp fixture.ok road.db
test "$(road version)" = 9
road map 0 60 > legacy.map
test "$(size legacy.map)" = 160
test "$(map_byte legacy.map 32)" = 0
test "$(map_addr legacy.map 34)" = 0a0a0001
test "$(map_addr legacy.map 54)" = 0a0a0002
test "$(map_addr legacy.map 94)" = 11121314
test "$(map_addr legacy.map 126)" = 51525354
reject road map 1 60
test "$(road version)" = 9
test "$(size road.db)" = 208
road grant 1
test "$(road version)" = 10
test "$(size road.db)" = 48744
"$bin" genkey > m.key
m=$("$bin" pubkey < m.key)
road invite 200 > inv200
road enroll 200 "$m" 192.0.2.30:51820 < inv200
road approve 200 "$m"
reject road map 200 60
reject road map 200 60 0
road grant 200 0
vers=$(road version)
road map 200 60 0 > m200.map
test "$(map_addr m200.map 34)" = 0a0a00c9
test "$(map_addr m200.map 54)" = 0a0a0001
bind_map 42 "$vers" m200.map m.key
# A record of any other size or kind is refused rather than misread.
head -c 208 road.db > shot.db
cp shot.db road.db
reject road version
reject road init 42
head -c 100 shot.db > road.db
reject road version
head -c 7 shot.db > road.db
reject road version
# Legacy V2 fixture, Road 42 version 11, with no enrolled devices.
{
    printf '\123\122\123\062\201\151\337\343\052\000\000\000\000\000\000\000\013\000\000\000\000\000\000\000'
    head -c 30424 /dev/zero
} > road.db
test "$(road version)" = 11
road policy all
test "$(road version)" = 12
test "$(size road.db)" = 48744
reject road policy unknown
echo 'PASS: Road persistence, enrollment, grants, members and map isolation'
