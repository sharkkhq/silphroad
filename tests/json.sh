#!/bin/bash
set -euo pipefail
if [ -n "${SILPHROAD_BIN-}" ]; then
    bin=$SILPHROAD_BIN
else
    bin=$(cd "$(dirname "$0")/.." && pwd)/build/silphroad
fi
test -x "$bin"

work=$(mktemp -d)
other=$(mktemp -d)
trap 'rm -rf "$work" "$other"' EXIT
reject() {
    if "$@" > "$other/out" 2> "$other/err"; then
        echo "unexpected success: $*" >&2
        exit 1
    fi
    test ! -s "$other/out"
    test -s "$other/err"
}

# Hub state: members, grantees, invitations and live presence.
cd "$work"
"$bin" road init 42 manual
"$bin" genkey > a.key
"$bin" genkey > b.key
"$bin" genkey > c.key
a=$("$bin" pubkey < a.key)
b=$("$bin" pubkey < b.key)
c=$("$bin" pubkey < c.key)
"$bin" road invite 0 > inv0
"$bin" road enroll 0 "$a" 192.0.2.1:51800 < inv0
"$bin" road invite 1 > inv1
"$bin" road enroll 1 "$b" 192.0.2.2:51800 < inv1
"$bin" road invite 2 > inv2
"$bin" road enroll 2 "$c" 192.0.2.3:51800 < inv2
"$bin" road invite 3 > /dev/null
"$bin" road approve 0 "$a"
"$bin" road approve 1 "$b"
"$bin" road grant 0 1
"$bin" road grant 0 2
"$bin" road grant 1 0
ver=$("$bin" road version)

"$bin" devices --json > "$work/devices.json"
python3 - "$work/devices.json" "$ver" "$a" "$b" "$c" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
ver, a, b, c = sys.argv[2:]
assert list(d) == ["id", "version", "policy", "hub_online", "presence_fresh", "hub_version", "members", "invited"], list(d)
assert d["id"] == "42" and d["version"] == ver and d["policy"] == "manual"
assert d["hub_online"] is False and d["presence_fresh"] is False and d["hub_version"] is None
assert d["invited"] == [3], d["invited"]
assert len(d["members"]) == 3
keys = ["slot", "address", "name", "approved", "connected", "version", "expires", "public_key", "endpoint", "grants"]
for m in d["members"]:
    assert list(m) == keys, list(m)
    assert m.pop('address') == f"10.10.0.{m['slot'] + 1}"
m0, m1, m2 = d["members"]
assert m0 == {"slot": 0, "name": None, "approved": True, "connected": False, "version": None,
              "expires": None, "public_key": a, "endpoint": "192.0.2.1:51800", "grants": [1, 2]}, m0
assert m1 == {"slot": 1, "name": None, "approved": True, "connected": False, "version": None,
              "expires": None, "public_key": b, "endpoint": "192.0.2.2:51800", "grants": [0]}, m1
assert m2 == {"slot": 2, "name": None, "approved": False, "connected": False, "version": None,
              "expires": None, "public_key": c, "endpoint": "192.0.2.3:51800", "grants": []}, m2
PY

python3 - "$ver" <<'PY'
import struct, sys, time
ver = int(sys.argv[1])
now = int(time.time())
peers = bytearray(254)
peers[0] = 1
peers[1] = 1
with open(".presence", "wb") as f:
    f.write(struct.pack("<QQB", now + 5, ver, 0) + bytes(peers) + b"\x00")
with open(".versions", "w") as f:
    f.write("hub 9.9.9 1\n0 1.2.3 1\n1 4.5.6 1\n2 7.8.9 1\n")
PY
(cd "$other" && "$bin" --dir "$work" devices --json > "$other/devices.json")
python3 - "$other/devices.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["hub_online"] is True and d["presence_fresh"] is True and d["hub_version"] == "9.9.9"
m0, m1, m2 = d["members"]
assert (m0["connected"], m0["version"]) == (True, "1.2.3")
assert (m1["connected"], m1["version"]) == (True, "4.5.6")
assert (m2["connected"], m2["version"]) == (False, None)
PY

python3 - "$ver" <<'PY'
import struct, sys, time
ver = int(sys.argv[1])
now = int(time.time())
peers = bytearray(254)
peers[0] = 1
peers[1] = 1
with open(".presence", "wb") as f:
    f.write(struct.pack("<QQB", now + 5, ver + 1, 0) + bytes(peers) + b"\x00")
PY
"$bin" devices --json > "$other/devices.json"
python3 - "$other/devices.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["hub_online"] is True and d["presence_fresh"] is False and d["hub_version"] == "9.9.9"
assert all(m["connected"] is False and m["version"] is None for m in d["members"])
PY

python3 - "$ver" <<'PY'
import struct, sys, time
ver = int(sys.argv[1])
now = int(time.time())
with open(".presence", "wb") as f:
    f.write(struct.pack("<QQB", now - 1, ver, 0) + bytes(254) + b"\x00")
PY
"$bin" devices --json > "$other/devices.json"
python3 - "$other/devices.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["hub_online"] is False and d["presence_fresh"] is False and d["hub_version"] is None
assert all(m["connected"] is False and m["version"] is None for m in d["members"])
PY

python3 - "$ver" <<'PY'
import struct, sys, time
ver = int(sys.argv[1])
now = int(time.time())
peers = bytearray(254)
peers[0] = 1
with open(".presence", "wb") as f:
    f.write(struct.pack("<QQB", now + 5, ver, 0) + bytes(peers) + b"\x00")
PY
printf 'hub not-a-version 1\n' > .versions
"$bin" devices --json > "$other/devices.json"
python3 - "$other/devices.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["hub_version"] is None
assert all(m["version"] is None for m in d["members"])
PY

mkdir "$other/bad"
printf x > "$other/bad/road.db"
reject "$bin" --dir "$work/missing" devices --json
reject "$bin" --dir "$other/bad" devices --json

# Native client runtime: status and services JSON.
if ! unshare -Urnm true 2>/dev/null; then
    echo 'Skipping isolated runtime checks: user namespaces unavailable' >&2
    exit 0
fi
unshare -Urnm --propagation private bash -euo pipefail -s -- "$bin" <<'EOF'
bin=$1
mount -t tmpfs tmpfs /run
d=$(mktemp -d)
mkdir -p /run/silphroad-client
cd "$d"
trap 'rm -rf "$d"' EXIT
sw=$("$bin" version --short)
proto=$("$bin" version | sed -n 's/.*(protocol \([0-9][0-9]*\)).*/\1/p')
test -n "$proto"

"$bin" status --json > status.json
python3 - "$sw" "$proto" <<'PY'
import json, sys
d = json.load(open("status.json"))
assert d.pop('api_version') == 1
assert list(d) == ["software_version", "protocol", "service_version", "hub_version", "hub_connected", "hub_transport", "presence_fresh", "degraded", "degraded_reason", "active_hub", "backup_hub", "dns", "peers"], list(d)
assert d["software_version"] == sys.argv[1]
assert d["protocol"] == int(sys.argv[2])
assert d["service_version"] is None and d["hub_version"] is None
assert d["hub_connected"] is False and d["presence_fresh"] is False and d["hub_transport"] == "udp"
assert (d['degraded'], d['degraded_reason'], d['active_hub'], d['backup_hub']) == (False, '', None, None)
assert list(d["dns"]) == ["mode", "address", "port"]
assert d["dns"] == {"mode": "none", "address": None, "port": None}
assert d["peers"] == []
PY
"$bin" services --json > services.json
python3 - <<'PY'
import json
assert json.load(open("services.json")) == {"api_version": 1, "available": False, "services": []}
PY

: > /run/silphroad-client/services
"$bin" services --json > services.json
python3 - <<'PY'
import json
assert json.load(open("services.json")) == {"api_version": 1, "available": True, "services": []}
PY
printf '10.10.0.2 abra tcp 7742\n10.10.0.3 dns-1 udp 5353\n' > /run/silphroad-client/services
"$bin" services --json > services.json
python3 - <<'PY'
import json
d = json.load(open("services.json"))
assert d.pop('api_version') == 1
assert list(d) == ["available", "services"]
assert d["available"] is True
assert d["services"] == [
    {"slot": 1, "address": "10.10.0.2", "name": "abra", "protocol": "tcp", "port": 7742},
    {"slot": 2, "address": "10.10.0.3", "name": "dns-1", "protocol": "udp", "port": 5353},
]
for s in d["services"]:
    assert list(s) == ["slot", "address", "name", "protocol", "port"], list(s)
PY
for bad in \
    '10.10.0.2 Abra tcp 7742\n' \
    '10.10.0.2 abra tcp 07742\n' \
    '10.10.0.2 abra tcp 0\n' \
    '10.10.0.2 abra tcp 65536\n' \
    '10.10.0.0 abra tcp 80\n' \
    '10.10.0.255 abra tcp 80\n' \
    '10.10.0.2 abra tcp 80 extra\n' \
    '10.10.0.2 abra tcp 80' \
    '10.10.0.2 "evil tcp 80\n' \
    '10.10.0.2 abra icmp 80\n' \
    '\n' \
    '10.10.0.2 abcdefghijklmnopqrstuvwxyzabcdefg tcp 80\n'
do
    printf '%b' "$bad" > /run/silphroad-client/services
    if "$bin" services --json > out 2> err; then
        echo "unexpected service acceptance: $bad" >&2
        exit 1
    fi
    test ! -s out
    test -s err
done
rm -f /run/silphroad-client/services

python3 - "$sw" <<'PY'
import struct, sys, time
now = int(time.time())
peers = bytearray(254)
peers[0] = 2
peers[1] = 1
peers[2] = 1
with open("/run/silphroad-client/.presence", "wb") as f:
    f.write(struct.pack("<QQB", now + 5, 8, 1) + bytes(peers) + b"\x00")
with open("/run/silphroad-client/peers", "w") as f:
    f.write("0 10.10.0.1 workstation\n1 10.10.0.2 laptop\n2 10.10.0.3 evil\"quote\n")
with open("/run/silphroad-client/version.info", "w") as f:
    f.write("client %s 1\nhub 9.9.9 1\n" % sys.argv[1])
with open("/run/silphroad-client/dns.info", "w") as f:
    f.write("127.53.10.10 5354 resolved\n")
PY
"$bin" status --json > status.json
python3 - "$sw" "$proto" <<'PY'
import json, sys
d = json.load(open("status.json"))
assert d["software_version"] == sys.argv[1] and d["protocol"] == int(sys.argv[2])
assert d["service_version"] == sys.argv[1] and d["hub_version"] == "9.9.9"
assert d["hub_connected"] is True and d["presence_fresh"] is True
assert d["dns"] == {"mode": "resolved", "address": "127.53.10.10", "port": 5354}
assert d['degraded'] is True and d['degraded_reason'] == 'relay_fallback'
assert d["peers"] == [
    {"slot": 0, "address": "10.10.0.1", "name": "workstation", "path": "direct", "degraded": False, "degraded_reason": "", "capabilities_known": False, "capabilities": []},
    {"slot": 1, "address": "10.10.0.2", "name": "laptop", "path": "relay", "relay_transport": "udp", "degraded": True, "degraded_reason": "relay_fallback", "capabilities_known": False, "capabilities": []},
    {"slot": 2, "address": "10.10.0.3", "name": None, "path": "relay", "relay_transport": "udp", "degraded": True, "degraded_reason": "relay_fallback", "capabilities_known": False, "capabilities": []},
], d["peers"]
PY

# Extended client report, including an observed sub-millisecond round trip.
python3 - <<'PY'
import struct
with open('/run/silphroad-client/.presence', 'ab') as f:
    f.write(struct.pack('<10Q', *range(1, 11)))
    f.write(struct.pack('<II', 32, 3) + bytes(252 * 4))
    f.write(struct.pack('<I', 7) + bytes(253 * 4))
    f.write(bytes([1, 1]) + bytes(252) + bytes(2))
PY
"$bin" status --json > status.json
python3 - <<'PY'
import json
d = json.load(open('status.json'))
keys = 'direct_tx direct_rx relay_tx relay_rx udp_again udp_drops tun_again tun_drops path_failovers active_probes'.split()
assert d['telemetry'] == dict(zip(keys, range(1, 11))), d
assert d['hub_transport'] == 'udp'
p, q, r = d['peers']
assert (p['rtt_ms'], p['jitter_ms']) == (32, 7)
assert q['direct_rtt_ms'] == 3 and q.get('rtt_ms') is None and q.get('jitter_ms') is None
assert 'rtt_ms' not in r and 'jitter_ms' not in r
PY

python3 - <<'PY'
import struct
with open('/run/silphroad-client/.presence', 'r+b') as f:
    f.seek(2638)
    f.write(bytes([1, 0]))
    f.write(struct.pack('<H', 1080) + struct.pack('<H', 960) + bytes(252 * 2) + bytes(4))
PY
"$bin" status --json > status.json
python3 - <<'PY'
import json
d = json.load(open('status.json'))
assert d['hub_transport'] == 'tcp' and d['degraded_reason'] == 'tcp_fallback'
assert d['peers'][1]['degraded_reason'] == 'tcp_fallback'
assert [p.get('path_mtu') for p in d['peers']] == [1080, 960, None]
PY
: > /run/silphroad-client/services
"$bin" doctor laptop > doctor-legacy.out
grep -Fq 'Services: none advertised' doctor-legacy.out
if grep -Fq 'outdated' doctor-legacy.out; then exit 1; fi

python3 - <<'PY'
import struct
path = '/run/silphroad-client/.presence'
with open(path, 'r+b') as f:
    data = f.read()
    data += bytes(8880 - len(data))
    data = bytearray(data)
    data[7472] = 1
    for offset, text in ((7473, b'192.0.2.2:51800'), (7538, b'192.0.2.3:51801')):
        data[offset:offset+len(text)] = text
        data[offset+64] = len(text)
    struct.pack_into('<I', data, 7604, 31)
    struct.pack_into('<I', data, 7608, 2)
    data[8620] = 1
    data[8621] = 1
    f.seek(0); f.write(data)
PY
"$bin" status --json > status.json
"$bin" events --json --once > events.json
python3 - <<'PY'
import json
for name in ('status.json', 'events.json'):
    d = json.load(open(name))
    assert (d['degraded'], d['degraded_reason'], d['active_hub'], d['backup_hub']) == (True, 'backup_hub', '192.0.2.2:51800', '192.0.2.3:51801'), d
    assert d['peers'][0]['capabilities_known'] and d['peers'][0]['capabilities'] == ['services', 'ping', 'tcp_relay', 'ipv6_inner', 'backup_hub']
    assert d['peers'][1]['capabilities_known'] and d['peers'][1]['capabilities'] == ['ping']
    assert not d['peers'][2]['capabilities_known'] and d['peers'][2]['capabilities'] == []
PY
"$bin" doctor 10.10.0.3 > doctor-unknown.out
grep -Fq 'peer is outdated (capabilities unknown)' doctor-unknown.out
"$bin" doctor 10.10.0.254 > doctor-offline.out
if grep -Fq 'outdated' doctor-offline.out; then exit 1; fi
"$bin" doctor laptop > doctor.out
"$bin" doctor workstation > doctor-current.out
grep -Fq 'peer is outdated (services capability not advertised)' doctor.out
grep -Fq 'Services: none advertised' doctor-current.out
if grep -Fq 'outdated' doctor-current.out; then exit 1; fi
"$bin" > summary
grep -Fxq 'Active hub: 192.0.2.2:51800' summary
grep -Fxq 'Backup hub: 192.0.2.3:51801' summary
grep -Fxq 'Degraded: backup_hub' summary
python3 - <<'PY'
path = '/run/silphroad-client/.presence'
with open(path, 'r+b') as f:
    f.seek(7472); f.write(b'\x00')
    f.seek(8620); f.write(bytes(2))
PY

printf '10.10.0.1 chat tcp 80\n10.10.0.1 ssh tcp 22\n' > /run/silphroad-client/services
printf '3 10.10.0.4 offline\n' >> /run/silphroad-client/peers
"$bin" > summary
grep -Fxq 'Hub: Connected' summary
grep -Fxq 'workstation  10.10.0.1  Direct  32 ms  Chat · SSH' summary
grep -Fxq 'laptop  10.10.0.2  Relay' summary
grep -Fxq '3 of 4 devices online' summary
printf '5 18446744073709551615 sr2\n' > /run/silphroad-client/local.info
printf '10.10.0.2 http tcp 80\n' > /run/silphroad-client/services
python3 - "$bin" <<'PY'
import json, subprocess, sys
bin = sys.argv[1]
def get(*args):
    return json.loads(subprocess.check_output([bin, *args]))
snapshot = get('events', '--json', '--once')
for data in snapshot, get('services', '--json'), get('status', '--json'):
    assert data['api_version'] == 1
    assert (data['address'], data['interface'], data['road']) == ('10.10.0.6', 'sr2', '18446744073709551615')
assert snapshot['event'] == 'snapshot' and snapshot['hub_transport'] == 'tcp'
assert snapshot['services'][0]['name'] == 'http'
assert snapshot['peers'][0] == dict(slot=0, address='10.10.0.1', name='workstation', path='direct', direct_rtt_ms=32, rtt_ms=32, jitter_ms=7, path_mtu=1080, degraded=False, degraded_reason='', capabilities_known=False, capabilities=[])
relay = snapshot['peers'][1]
assert relay['relay_transport'] == 'tcp' and relay['direct_rtt_ms'] == 3
assert relay['rtt_ms'] is None and relay['jitter_ms'] is None
assert snapshot['peers'][2]['rtt_ms'] is None
PY
printf 'none 0 hosts\n' > /run/silphroad-client/dns.info
"$bin" status --json > status.json
python3 - <<'PY'
import json
assert json.load(open("status.json"))["dns"] == {"mode": "hosts", "address": None, "port": None}
PY
printf '127.53.10.10 53 hosts\n' > /run/silphroad-client/dns.info
"$bin" status --json > status.json
python3 - <<'PY'
import json
assert json.load(open("status.json"))["dns"] == {"mode": "hosts", "address": "127.53.10.10", "port": 53}
PY
printf '127.53.10.10 0 resolved\n' > /run/silphroad-client/dns.info
"$bin" status --json > status.json
python3 - <<'PY'
import json
assert json.load(open("status.json"))["dns"] == {"mode": "none", "address": None, "port": None}
PY

printf 'client 0.0.1 1\n' > /run/silphroad-client/version.info
"$bin" status --json > status.json
python3 - <<'PY'
import json
d = json.load(open("status.json"))
assert d["service_version"] == "0.0.1" and d["hub_version"] is None
PY
printf 'client bad version\n' > /run/silphroad-client/version.info
"$bin" status --json > status.json
python3 - <<'PY'
import json
d = json.load(open("status.json"))
assert d["service_version"] is None and d["hub_version"] is None
PY

python3 - <<'PY'
import struct, time
now = int(time.time())
peers = bytearray(254)
peers[0] = 1
with open("/run/silphroad-client/.presence", "wb") as f:
    f.write(struct.pack("<QQB", now + 5, 8, 0) + bytes(peers) + b"\x00")
with open("/run/silphroad-client/version.info", "w") as f:
    f.write("client 0.0.1 1\nhub 9.9.9 1\n")
PY
"$bin" status --json > status.json
python3 - <<'PY'
import json
d = json.load(open("status.json"))
assert d["presence_fresh"] is True and d["hub_connected"] is False
assert d["service_version"] == "0.0.1" and d["hub_version"] is None
assert d["degraded_reason"] == 'hub_unreachable'
assert d["peers"] == [{"slot": 0, "address": "10.10.0.1", "name": "workstation", "path": "relay", "relay_transport": "udp", "degraded": True, "degraded_reason": "relay_fallback", "capabilities_known": False, "capabilities": []}]
PY

printf '\003' | dd of=/run/silphroad-client/.presence bs=1 seek=17 conv=notrunc status=none
"$bin" status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert not d["presence_fresh"] and not d["peers"]'
python3 - <<'PY'
import struct, time
now = int(time.time())
with open("/run/silphroad-client/.presence", "wb") as f:
    f.write(struct.pack("<QQB", now - 1, 8, 1) + bytes(254) + b"\x00")
PY
"$bin" status --json > status.json
python3 - <<'PY'
import json
d = json.load(open("status.json"))
assert d["presence_fresh"] is False and d["hub_connected"] is False
assert d["service_version"] is None and d["hub_version"] is None
assert d["dns"] == {"mode": "none", "address": None, "port": None}
assert d["peers"] == []
PY
python3 - "$bin" <<'PY'
import json, signal, struct, subprocess, sys, time
signal.alarm(8)
with subprocess.Popen([sys.argv[1], 'events', '--json'], stdout=subprocess.PIPE) as proc:
    try:
        assert json.loads(proc.stdout.readline())['event'] == 'snapshot'
        with open('/run/silphroad-client/.presence','wb') as f:
            f.write(struct.pack('<QQBB', int(time.time())+10, 1, 1, 2)+bytes(254))
        open('/run/silphroad-client/services', 'w').close()
        assert {json.loads(proc.stdout.readline())['event'] for _ in range(3)} == {'connectivity_changed', 'peer_changed', 'services_changed'}
        with open('/run/silphroad-client/.presence','r+b') as f:
            f.seek(17)
            f.write(b'\x01')
        assert json.loads(proc.stdout.readline()) == {'api_version':1, 'event':'peer_changed'}
    finally:
        proc.terminate()
PY
EOF
