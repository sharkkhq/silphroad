#!/bin/bash
set -euo pipefail
exec unshare --map-auto -Urnmupf --mount-proc --propagation private bash -euo pipefail -c "$(cat <<'ISOLATED'
bin=$PWD/build/silphroad
for dir in /run /var/lib /opt /etc/systemd/system /usr/local/bin; do mount -t tmpfs tmpfs "$dir"; done
for empty in /usr/share/empty.sshd /var/empty /run/sshd; do
    if [ -d "$empty" ]; then mount -t tmpfs tmpfs "$empty"; chmod 755 "$empty"; fi
done
cd /opt

# Add two local test users with home directories for operator + real OpenSSH tests.
cp /etc/passwd /opt/passwd
cp /etc/group /opt/group
mkdir -p /opt/home/silphop /opt/home/silphop2
chown 42001:42001 /opt/home/silphop
chown 42002:42002 /opt/home/silphop2
cat >> /opt/passwd <<'EOF'
silphop:x:42001:42001:Silph Operator:/opt/home/silphop:/bin/sh
silphop2:x:42002:42002:Silph Operator 2:/opt/home/silphop2:/bin/sh
EOF
cat >> /opt/group <<'EOF'
silphop:x:42001:
silphop2:x:42002:
EOF
mount --bind /opt/passwd /etc/passwd
mount --bind /opt/group /etc/group

# Isolated /etc/ssh for workstation (with real sshd_config including sshd_config.d).
mkdir -p /opt/etc_ssh/sshd_config.d /opt/etc_ssh/ssh_config.d
cat > /opt/etc_ssh/sshd_config <<'EOF'
Include /etc/ssh/sshd_config.d/*.conf
Port 22
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
UsePAM no
AuthorizedKeysFile .ssh/authorized_keys
EOF
ssh-keygen -q -t ed25519 -N '' -f /opt/etc_ssh/ssh_host_ed25519_key
mount --bind /opt/etc_ssh /etc/ssh

# Bind-mount /etc/hosts to exercise the EBUSY safe in-place fallback too.
printf '192.0.2.1 jumpgate\n' > /opt/hosts
mount --bind /opt/hosts /etc/hosts

# Ensure resolvectl fails cleanly in isolated ns so /etc/hosts fallback is exercised
# while the live UDP DNS responder on 127.53.10.10:53 is also queried directly.
cat > /opt/resolvectl <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x /opt/resolvectl
if [ -e /usr/bin/resolvectl ]; then mount --bind /opt/resolvectl /usr/bin/resolvectl; fi

cat > /opt/systemctl <<'EOF'
#!/bin/sh
case $1 in
    list-units|daemon-reload|reload|stop) exit 0;;
    list-unit-files) exit 1;;
    enable)
        case "$*" in
            *'silphroad-control.socket'*) exit 0;;
            *'silphroad-client.service'*) touch /run/enabled; exit 0;;
        esac
        exit 1;;
    disable) rm -f /run/enabled; exit 0;;
    is-active)
        case "$*" in
            *'silphroad-client.service'*) test -e /run/enabled;;
            *) exit 1;;
        esac;;
    *) exit 1;;
esac
EOF
chmod +x /opt/systemctl
mount --bind /opt/systemctl /usr/bin/systemctl

hostname workstation
ip link set lo up
ip netns add laptop
ip link add host0 type veth peer name node0 netns laptop
ip addr add 192.0.2.1/24 dev host0
ip link set host0 up
ip -n laptop addr add 192.0.2.2/24 dev node0
ip -n laptop link set node0 up
ip -n laptop link set lo up

reject() { if "$@" >/dev/null 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi; }
wait_for() {
    for i in {1..240}; do if "$@"; then return; fi; sleep .1; done
    echo "timeout waiting for $*" >&2
    exit 1
}
trap 'jobs -pr | xargs -r kill 2>/dev/null || true' EXIT

# Start Hub on 192.0.2.1:51800 with default-connect policy.
"$bin" road init 42 all
"$bin" genkey > hub.key
pub=$("$bin" pubkey < hub.key)
hub=192.0.2.1:51800
"$bin" hub 0.0.0.0:51800 < hub.key &
wait_for test -e /opt/.presence

# Install operator socket for silphop (uid 42001).
"$bin" install silphop
test -f /etc/ssh/ssh_config.d/50-silphroad.conf
grep -Fq 'GlobalKnownHostsFile /run/silphroad-client/known_hosts' /etc/ssh/ssh_config.d/50-silphroad.conf

socket_unit=/etc/systemd/system/silphroad-control.socket
sock=$(sed -n 's/^ListenStream=//p' "$socket_unit")
operator=$(sed -n 's/^SocketUser=//p' "$socket_unit")
handler=$(sed -n 's/^ExecStart=//p' /etc/systemd/system/silphroad-control@.service)
systemd-socket-activate --accept --inetd -l "$sock" $handler 2>/opt/socket.log &
wait_for test -S "$sock"
chown "$operator" "$sock"
chmod 600 "$sock"

op_cmd() {
    setpriv --reuid=42001 --regid=42001 --clear-groups env HOME=/opt/home/silphop PATH=/usr/local/bin:/usr/bin:/bin /usr/local/bin/silphroad "$@"
}

# Enroll workstation (slot 0 -> 10.10.0.1) via operator socket and laptop (slot 1 -> 10.10.0.2).
op_cmd up jumpgate <<<yes > /opt/up.log &
up_pid=$!
wait_for grep -q 'Waiting for' /opt/up.log
"$bin" genkey > /opt/laptop.key
"$bin" request "$hub" "$pub" laptop < /opt/laptop.key > /dev/null
"$bin" approve workstation <<<yes > /dev/null
"$bin" approve laptop <<<yes > /dev/null
wait "$up_pid"

# Verify updated service unit security & capabilities.
unit=/etc/systemd/system/silphroad-client.service
grep -Fq 'RuntimeDirectoryMode=0755' "$unit"
grep -Fq 'CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE' "$unit"
grep -Fq 'ExecStopPost=-/var/lib/silphroad/silphroad dns-cleanup' "$unit"
systemd-analyze verify "$unit"

# Start workstation service daemon (with umask 022 via resume).
mkdir -m755 /run/silphroad-client
start=$(sed -n 's/^ExecStart=//p' "$unit")
(cd /run/silphroad-client && exec $start) &

# Prepare isolated laptop namespace (own /etc/ssh, /var/lib/silphroad, /run/silphroad-client, real sshd on :22).
mkdir -p /opt/laptop_ssh/sshd_config.d /opt/laptop_run /opt/laptop_var
chmod 755 /opt/laptop_run
chmod 700 /opt/laptop_var
ssh-keygen -q -t ed25519 -N '' -f /opt/laptop_ssh/ssh_host_ed25519_key
cat > /opt/laptop_ssh/sshd_config <<'EOF'
Include /etc/ssh/sshd_config.d/*.conf
Port 22
ListenAddress 10.10.0.2
HostKey /etc/ssh/ssh_host_ed25519_key
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
UsePAM no
StrictModes no
PidFile /run/silphroad-client/sshd.pid
AuthorizedKeysFile .ssh/authorized_keys
EOF
cat > /opt/laptop_ssh/sshd_config.d/50-silphroad.conf <<'EOF'
Match Address 10.10.0.0/24 User silphop
    PubkeyAuthentication yes
    AuthorizedKeysFile .ssh/authorized_keys /run/silphroad-client/authorized_keys
Match all
EOF
cp /opt/laptop.key /opt/laptop_var/node.key
chmod 600 /opt/laptop_var/node.key

ip netns exec laptop unshare -m bash -euo pipefail -c "
    mount --bind /opt/laptop_ssh /etc/ssh
    mount --bind /opt/laptop_run /run/silphroad-client
    mount --bind /opt/laptop_var /var/lib/silphroad
    printf '192.0.2.1 jumpgate\n' > /opt/laptop_hosts
    mount --bind /opt/laptop_hosts /etc/hosts
    umask 022
    cd /run/silphroad-client
    \"$bin\" service 192.0.2.1:51800 \"$pub\" 42 5 1 < /var/lib/silphroad/node.key &
    for i in \$(seq 1 100); do
        if ip -4 addr show | grep -q '10\.10\.0\.2/'; then break; fi
        sleep 0.1
    done
    exec /usr/sbin/sshd -D -e -f /etc/ssh/sshd_config 2>/opt/laptop_sshd.log
" &

# Wait for tunnel + directory sync on workstation.
wait_for grep -Fq 'laptop' /run/silphroad-client/peers
wait_for grep -Fq 'laptop.road' /run/silphroad-client/known_hosts
wait_for grep -Fq 'laptop.road' /etc/hosts

# 1. Verify OS DNS resolution (/etc/hosts fallback) and ping by .road name!
getent ahostsv4 laptop.road | grep -Fq '10.10.0.2'
getent ahostsv4 workstation.road | grep -Fq '10.10.0.1'
grep -Fxq '192.0.2.1 jumpgate' /etc/hosts
wait_for ping -c1 -W1 -q laptop.road >/dev/null

# 2. Verify silphroad status shows DNS info and named peer!
status_out=$(op_cmd status)
echo "$status_out" | grep -Fq 'DNS: 127.53.10.10:53 (.road, hosts)'
echo "$status_out" | grep -Fq 'laptop  10.10.0.2'

# 3. Verify live UDP DNS responder on 127.53.10.10:53 (A, AAAA NODATA, PTR, NXDOMAIN, REFUSED).
node - <<'NODE'
const dgram = require('node:dgram');
const assert = require('node:assert');

function encodeName(name) {
  const parts = name.split('.').filter(Boolean);
  const bufs = [];
  for (const p of parts) {
    const b = Buffer.from(p, 'ascii');
    bufs.push(Buffer.from([b.length]), b);
  }
  bufs.push(Buffer.from([0]));
  return Buffer.concat(bufs);
}

function query(txid, name, qtype) {
  return new Promise((resolve, reject) => {
    const sock = dgram.createSocket('udp4');
    const hdr = Buffer.alloc(12);
    hdr.writeUInt16BE(txid, 0);
    hdr.writeUInt16BE(0x0100, 2); // RD=1
    hdr.writeUInt16BE(1, 4);      // QDCOUNT=1
    const qname = encodeName(name);
    const tail = Buffer.alloc(4);
    tail.writeUInt16BE(qtype, 0);
    tail.writeUInt16BE(1, 2);
    const pkt = Buffer.concat([hdr, qname, tail]);
    const timer = setTimeout(() => { sock.close(); reject(new Error('DNS timeout: ' + name)); }, 2000);
    sock.once('message', (msg) => {
      clearTimeout(timer);
      sock.close();
      resolve({ msg, qend: 12 + qname.length + 4 });
    });
    sock.send(pkt, 53, '127.53.10.10');
  });
}

(async () => {
  // A laptop.road -> 10.10.0.2
  let r = await query(0x1111, 'laptop.road', 1);
  assert.strictEqual(r.msg.readUInt16BE(0), 0x1111);
  assert.strictEqual(r.msg[3] & 0x0f, 0);
  assert.strictEqual(r.msg[2] & 0x04, 0x04); // AA=1
  assert.strictEqual(r.msg.readUInt16BE(6), 1);
  assert.deepStrictEqual(Array.from(r.msg.subarray(r.qend + 12, r.qend + 16)), [10, 10, 0, 2]);

  // A workstation (bare) -> 10.10.0.1
  r = await query(0x1112, 'workstation', 1);
  assert.strictEqual(r.msg[3] & 0x0f, 0);
  assert.deepStrictEqual(Array.from(r.msg.subarray(r.qend + 12, r.qend + 16)), [10, 10, 0, 1]);

  // AAAA laptop.road -> NODATA (RCODE=0, ANCOUNT=0, AA=1)
  r = await query(0x1113, 'laptop.road', 28);
  assert.strictEqual(r.msg[3] & 0x0f, 0);
  assert.strictEqual(r.msg[2] & 0x04, 0x04);
  assert.strictEqual(r.msg.readUInt16BE(6), 0);

  // A missing.road -> NXDOMAIN (RCODE=3, AA=1)
  r = await query(0x1114, 'missing.road', 1);
  assert.strictEqual(r.msg[3] & 0x0f, 3);
  assert.strictEqual(r.msg[2] & 0x04, 0x04);

  // PTR 2.0.10.10.in-addr.arpa -> laptop.road.
  r = await query(0x1115, '2.0.10.10.in-addr.arpa', 12);
  assert.strictEqual(r.msg[3] & 0x0f, 0);
  assert.strictEqual(r.msg.readUInt16BE(6), 1);
  const rdlen = r.msg.readUInt16BE(r.qend + 10);
  const rdata = r.msg.subarray(r.qend + 12, r.qend + 12 + rdlen);
  assert.deepStrictEqual(rdata, encodeName('laptop.road'));

  // A example.com -> REFUSED (RCODE=5, AA=0)
  r = await query(0x1116, 'example.com', 1);
  assert.strictEqual(r.msg[3] & 0x0f, 5);
  assert.strictEqual(r.msg[2] & 0x04, 0);
  console.log('PASS: live UDP DNS responder (A, bare, AAAA NODATA, NXDOMAIN, PTR, REFUSED)');
})();
NODE

# 4. Real cold-start end-to-end SSH over the Road via `silphroad ssh` with leading SSH flags!
# No ~/.ssh/id_ed25519, no ~/.ssh/known_hosts, no ssh-copy-id, and no pre-waiting!
test ! -e /opt/home/silphop/.ssh/id_ed25519
test ! -e /opt/home/silphop/.ssh/known_hosts
test ! -e /opt/home/silphop/.ssh/authorized_keys
test ! -e /var/lib/silphroad/ssh_user.pub
ssh_out=$(op_cmd ssh -o BatchMode=yes -o StrictHostKeyChecking=yes silphop@laptop echo road-ssh-ok </dev/null)
test "$ssh_out" = 'road-ssh-ok'
test -f /opt/home/silphop/.ssh/id_ed25519.pub
test -f /var/lib/silphroad/ssh_user.pub
grep -Fq 'from="10.10.0.1" ssh-ed25519 ' /opt/laptop_run/authorized_keys
grep -Fq 'workstation.road' /opt/laptop_run/authorized_keys
echo 'PASS: cold-start zero-password, verified-host-key silphroad ssh over encrypted Road tunnel'

# A silent network loss must return control locally without a TCP reset.
op_cmd ssh -G -o ServerAliveInterval=8 laptop </dev/null | grep -Fx 'serveraliveinterval 8'
op_cmd ssh -o BatchMode=yes silphop@laptop 'echo ready; sleep 60' </dev/null >ssh.out 2>ssh.err &
ssh_pid=$!
wait_for grep -Fxq ready ssh.out
ip route add blackhole 10.10.0.2/32
timeout 28 tail --pid="$ssh_pid" -f /dev/null
ssh_rc=0
wait "$ssh_pid" || ssh_rc=$?
test "$ssh_rc" = 255
grep -Fiq 'not responding' ssh.err
ip route del blackhole 10.10.0.2/32
echo 'PASS: silent SSH loss returns to the local shell'

# 5. Verify operator SSH enable/disable security boundary and status!
reject op_cmd firewall apply
reject op_cmd firewall cleanup
reject op_cmd ssh enable root
reject op_cmd ssh enable silphop2
op_cmd ssh enable | grep -Fq 'Road SSH enabled for silphop'
test -f /etc/ssh/sshd_config.d/50-silphroad.conf
if command -v iptables >/dev/null; then
    iptables -S | grep -E -- '--dport 22 .* -j ACCEPT$'
fi
grep -Fq 'Match Address 10.10.0.0/24 User silphop' /etc/ssh/sshd_config.d/50-silphroad.conf
sshd -t
op_cmd ssh status | grep -Fq 'Incoming Road SSH: Enabled (user silphop)'
op_cmd ssh status | grep -Fq 'host key published, user key published'

# Also test ssh disable cleans drop-in.
op_cmd ssh disable | grep -Fq 'Road SSH disabled.'
test ! -e /etc/ssh/sshd_config.d/50-silphroad.conf
if command -v iptables >/dev/null; then
    reject grep -F -- '--dport 22 ' <<< "$(iptables -S)"
fi
op_cmd ssh status | grep -Fq 'Incoming Road SSH: Disabled'

# 6. Verify revocation removes laptop from DNS and drops workstation's SSH key from laptop!
"$bin" road revoke 0 1
"$bin" road revoke 1 0
wait_for bash -c '! grep -Fq "laptop" /run/silphroad-client/peers'
wait_for bash -c '! grep -Fq "10.10.0.1" /opt/laptop_run/authorized_keys'
! grep -Fq 'laptop.road' /etc/hosts

# Verify dns-cleanup strips the Silph Road block while preserving original /etc/hosts.
"$bin" dns-cleanup
! grep -Fq '# BEGIN SILPHROAD' /etc/hosts
grep -Fxq '192.0.2.1 jumpgate' /etc/hosts
echo 'PASS: live DNS, PTR, /etc/hosts fallback, operator SSH boundary, end-to-end silphroad ssh and revocation'
ISOLATED
)"
