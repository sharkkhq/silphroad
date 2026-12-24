import { createServer } from 'node:http';
import { createHash, timingSafeEqual } from 'node:crypto';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { readFileSync } from 'node:fs';
import { isIPv4 } from 'node:net';
import { fileURLToPath } from 'node:url';

const [origin, hub, hub_key, port = '8080'] = process.argv.slice(2);
const binary = fileURLToPath(new URL('../build/silphroad', import.meta.url));
const run = promisify(execFile);
const digest = data => createHash('sha256').update(data).digest('hex');
const key = s => typeof s === 'string' && /^[A-Za-z0-9+/]{43}=$/.test(s) &&
  Buffer.from(s, 'base64').toString('base64') === s && !Buffer.from(s, 'base64').equals(Buffer.alloc(32));
const endpoint = s => typeof s === 'string' && /^[\d.]+:[1-9]\d{0,4}$/.test(s) &&
  isIPv4(s.split(':')[0]) && parseInt(s) > 0 && parseInt(s) < 224 && Number(s.split(':')[1]) <= 65535;
if (!/^https:\/\/[a-z0-9.-]+(:\d+)?$/.test(origin) || new URL(origin).origin !== origin ||
    !endpoint(hub) || !key(hub_key) || !/^\d+$/.test(port) || Number(port) > 65535) {
  throw Error('Usage in Road directory: node /path/dashboard/server.mjs https://road.example.com HUB_IP:PORT HUB_PUBLIC_KEY [PORT] < admin.password');
}
const password = readFileSync(0, 'utf8').trim();
if (!/^[!-~]{32,}$/.test(password)) throw Error('Supply a random admin password (32+ printable ASCII characters) on stdin');
const auth = Buffer.from(digest('Basic ' + Buffer.from('admin:' + password).toString('base64')));
const assets = new Map();
for (const [path, file, type] of [
  ['/', 'index.html', 'text/html'], ['/style.css', 'style.css', 'text/css'],
  ['/app.js', 'app.js', 'text/javascript'], ['/install.sh', 'install.sh', 'text/plain'],
  ['/silphroad-linux-x86_64', '../build/silphroad', 'application/octet-stream']
]) assets.set(path, { type, data: readFileSync(new URL(file, import.meta.url)) });
for (const name of ['inter', 'source-serif-4', 'source-code-pro', 'phosphor']) {
  for (const [suffix, type] of [['.woff2', 'font/woff2'], ['-LICENSE.txt', 'text/plain']]) {
    const path = `/fonts/${name}${suffix}`;
    assets.set(path, { type, data: readFileSync(new URL('.' + path, import.meta.url)) });
  }
}
const scriptHash = digest(assets.get('/install.sh').data);
const clientHash = digest(assets.get('/silphroad-linux-x86_64').data);

class RequestError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}
async function road(op, args = [], input) {
  const task = run(binary, ['road', op, ...args.map(String)], { timeout: 10000, encoding: 'buffer' });
  if (input) {
    task.child.stdin.on('error', err => { if (err.code !== 'EPIPE') console.error(err.code); });
    task.child.stdin.end(input + '\n');
  }
  try {
    const { stdout } = await task;
    return op === 'map' ? stdout.toString('base64') : stdout.toString().trim();
  } catch (err) {
    const message = String(err.stderr).trim();
    if (/^(Road rejected operation|enrolled public key mismatch|map denied)/.test(message)) {
      throw new RequestError(409, message);
    }
    throw err;
  }
}
async function snapshot() {
  const [header, ...rows] = (await road('status')).split('\n');
  const [id, version] = header.split(' ');
  const members = [], invited = [];
  for (const row of rows) {
    const [slot, approved, public_key, endpoint, ...peers] = row.split(' ');
    if (!approved) invited.push(Number(slot));
    else members.push({ slot: Number(slot), approved: approved === '1', public_key, endpoint, grants: peers.map(Number) });
  }
  return { id, version, hub, hub_key, members, invited };
}
await snapshot();

const slot = n => Number.isInteger(n) && n >= 0 && n < 254;
const operations = new Map([
  ['invite', { slot }], ['approve', { slot, public_key: key }],
  ['grant', { slot, peer: slot }], ['revoke', { slot, peer: slot }],
  ['enroll', { slot, public_key: key, endpoint, invitation: key }],
  ['map', { slot, ttl: n => Number.isSafeInteger(n) && n > 0, peer: slot }]
]);
const issuing = new Set();
async function post(req, op) {
  const schema = operations.get(op);
  if (!schema) throw new RequestError(404, 'Unknown operation');
  if (req.headers['content-type']?.split(';')[0].trim() !== 'application/json') throw new RequestError(415, 'Expected application/json');
  const chunks = [];
  let bytes = 0;
  for await (const chunk of req) {
    chunks.push(chunk);
    bytes += chunk.length;
    if (bytes > 4096) throw new RequestError(413, 'Request too large');
  }
  let data;
  try { data = JSON.parse(Buffer.concat(chunks).toString()); } catch { throw new RequestError(400, 'Invalid JSON'); }
  if (!data || Object.keys(data).length !== Object.keys(schema).length ||
      !Object.entries(schema).every(([field, check]) => check(data[field])) || data.slot === data.peer) {
    throw new RequestError(400, 'Expected distinct valid fields: ' + Object.keys(schema).join(', '));
  }
  if (op === 'invite') {
    if (issuing.has(data.slot)) throw new RequestError(409, 'Invitation already in progress');
    issuing.add(data.slot);
    try {
      const invitation = await road('invite', [data.slot]);
      const { id, version } = await snapshot();
      const command = `sudo bash -c 'set -eu; f=$(mktemp); trap "rm -f -- \\"$f\\"" EXIT; curl -qfsS --proto =https ${origin}/install.sh -o "$f"; echo "${scriptHash}  $f" | sha256sum -c -; bash "$f" ${origin} ${clientHash} ${hub} ${hub_key} ${id} ${version} ${data.slot}'`;
      return { invitation, command };
    } finally {
      issuing.delete(data.slot);
    }
  }
  const args = Object.keys(schema).filter(field => field !== 'invitation').map(field => data[field]);
  const result = await road(op, args, data.invitation);
  if (op === 'map') return { map: result };
  return {};
}

const server = createServer(async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('Content-Security-Policy', "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; object-src 'none'; form-action 'none'");
  res.setHeader('Referrer-Policy', 'no-referrer');
  const send = (status, value) => {
    res.writeHead(status, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(value));
  };
  try {
    const path = req.url;
    if (req.headers.origin !== undefined && req.headers.origin !== origin) throw new RequestError(403, 'Unexpected origin');
    if (path !== '/install.sh' && path !== '/silphroad-linux-x86_64' &&
        !timingSafeEqual(auth, Buffer.from(digest(req.headers.authorization || '')))) {
      res.setHeader('WWW-Authenticate', 'Basic realm="Silph Road"');
      return send(401, { error: 'Admin login required' });
    }
    if (req.method === 'GET' && assets.has(path)) {
      const { type, data } = assets.get(path);
      res.writeHead(200, { 'Content-Type': type });
      return res.end(data);
    }
    if (req.method === 'GET' && path === '/api/road') return send(200, await snapshot());
    if (req.method === 'POST' && path.startsWith('/api/')) return send(200, await post(req, path.slice(5)));
    send(404, { error: 'Unknown route' });
  } catch (err) {
    if (err instanceof RequestError) return send(err.status, { error: err.message });
    console.error('Coordinator operation failed:', err.code, err.stderr?.toString().trim());
    send(500, { error: 'Coordinator failure; check Road state before retrying' });
  }
});
server.listen(Number(port), '127.0.0.1', () => console.log(`Listening on 127.0.0.1:${server.address().port}`));
