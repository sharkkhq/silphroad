import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { randomBytes, createHash } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const cwd = mkdtempSync(join(tmpdir(), 'road-api-'));
const bin = resolve('build/silphroad');
const cli = (...args) => execFileSync(bin, args, { cwd });
const key = () => execFileSync(bin, ['pubkey'], { input: cli('genkey') }).toString().trim();
const password = randomBytes(32).toString('hex');
const origin = 'https://road.example.com';
const auth = { Authorization: 'Basic ' + Buffer.from('admin:' + password).toString('base64') };
const id = '9007199254740993';
cli('road', 'init', id);
const server = spawn(process.execPath, [resolve('dashboard/server.mjs'), origin, '192.0.2.1:51800', key(), '0'], { cwd, stdio: ['pipe', 'pipe', 'inherit'] });
server.stdin.end(password);
try {
  const [line] = await Promise.race([once(server.stdout, 'data'), once(server, 'exit')]);
  const base = 'http://' + line.toString().trim().split(' ').at(-1);
  async function api(op, data, status = 200, source = origin) {
    const res = await fetch(base + '/api/' + op, { method: data ? 'POST' : 'GET', headers: { ...auth, Origin: source, 'Content-Type': 'application/json' }, body: JSON.stringify(data) });
    const body = await res.json();
    assert.equal(res.status, status, body.error);
    assert.equal(res.headers.get('cache-control'), 'no-store');
    return body;
  }
  for (const path of ['/', '/api/road', '/style.css', '/app.js']) {
    assert.equal((await fetch(base + path)).status, 401);
    assert.equal((await fetch(base + path, { headers: auth })).status, 200);
  }
  const css = await (await fetch(base + '/style.css', { headers: auth })).text();
  const fonts = [...css.matchAll(/url\("([^"]+\.woff2)"\)/g)];
  assert.equal(fonts.length, 3);
  for (const [, path] of fonts) {
    assert.equal((await fetch(base + path)).status, 401);
    const res = await fetch(base + path, { headers: { ...auth, Origin: origin } });
    assert.equal(res.headers.get('content-type'), 'font/woff2');
    assert.equal(Buffer.from(await res.arrayBuffer()).toString('ascii', 0, 4), 'wOF2');
  }
  assert.equal((await fetch(base + '/road.db', { headers: auth })).status, 404);
  assert.equal((await api('road')).id, id);
  await api('invite', { slot: 1 }, 403, 'https://other.example.com');
  for (const slot of [254, -1, '0', null, 0.1]) await api('invite', { slot }, 400);
  const hashes = [];
  for (const asset of ['/install.sh', '/silphroad-linux-x86_64']) {
    const res = await fetch(base + asset);
    assert.equal(res.status, 200);
    hashes.push(createHash('sha256').update(Buffer.from(await res.arrayBuffer())).digest('hex'));
  }
  for (const slot of [0, 253]) {
    const { invitation, command } = await api('invite', { slot });
    assert(!command.includes(invitation));
    for (const hash of hashes) assert(command.includes(hash));
    execFileSync('bash', ['-n', '-c', command]);
    assert(!JSON.stringify(await api('road')).includes(invitation));
    const public_key = key();
    const enrollment = { slot, public_key, invitation, endpoint: '192.0.2.2:51820' };
    await api('enroll', enrollment);
    await api('enroll', enrollment, 409);
    await api('approve', { slot, public_key: key() }, 409);
    await api('approve', { slot, public_key });
  }
  const pair = { slot: 0, peer: 253 };
  await api('grant', pair);
  const { members } = await api('road');
  assert.deepEqual(members.map(m => m.grants), [[253], []]);
  const { map } = await api('map', { ...pair, ttl: 60 });
  assert(Buffer.from(map, 'base64').length > 0);
  await api('revoke', pair);
  await api('map', { ...pair, ttl: 60 }, 409);
  console.log('PASS: authenticated dashboard, downloads, enrollment, policy and maps');
} finally {
  server.kill();
  rmSync(cwd, { recursive: true });
}
