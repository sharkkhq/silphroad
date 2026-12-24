import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { connect } from 'node:net';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const cwd = mkdtempSync(join(tmpdir(), 'road-api-'));
const bin = resolve('build/silphroad');
const dashboard = resolve('build/dashboard');
const cli = (...args) => execFileSync(bin, args, { cwd });
const key = () => execFileSync(bin, ['pubkey'], { input: cli('genkey') }).toString().trim();
const password = randomBytes(32).toString('hex');
const origin = 'https://road.example.com';
const hub = '192.0.2.1:51800';
const hubKey = key();
const id = '9007199254740993';
const zeroKey = 'A'.repeat(43) + '=';

function crc32(data) {
  let crc = 0xffffffff;
  for (const byte of data) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit += 1) crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1));
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function expectStartupFailure(args, input, directory = cwd) {
  const result = spawnSync(dashboard, args, { cwd: directory, input, encoding: 'utf8', timeout: 5000 });
  if (result.error && result.error.code !== 'EPIPE') {
    assert.equal(result.error, undefined, `dashboard should reject startup cleanly: ${JSON.stringify(args)}`);
  }
  assert.equal(result.signal, null, `dashboard should reject startup quickly: ${JSON.stringify(args)}`);
  assert.notEqual(result.status, 0, `dashboard should reject startup: ${JSON.stringify(args)}`);
  assert(!result.stdout.includes('Listening on'), 'rejected dashboard must not report listening');
}

function checkSecurityHeaders(res) {
  assert.equal(res.headers.get('cache-control'), 'no-store');
  assert.equal(res.headers.get('x-content-type-options'), 'nosniff');
  assert.equal(res.headers.get('referrer-policy'), 'no-referrer');
  assert.equal(res.headers.get('content-security-policy'),
    "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; object-src 'none'; form-action 'none'");
  assert.equal(res.headers.get('www-authenticate'), null, 'HTTP Basic Auth must never be advertised');
}

function writePresence(directory, currentVersion, connectedSlots) {
  // cli.Presence: until_sec: u64, version: u64, connected: bool (1 byte), peers: [254]u8, pad to 272 bytes
  const buf = Buffer.alloc(272);
  const untilSec = BigInt(Math.floor(Date.now() / 1000) + 10);
  buf.writeBigUInt64LE(untilSec, 0);
  buf.writeBigUInt64LE(BigInt(currentVersion), 8);
  buf[16] = 1;
  for (const slot of connectedSlots) {
    buf[17 + slot] = 1;
  }
  writeFileSync(join(directory, '.presence'), buf);
}

function writeVersions(directory, hubEntry, peerEntries = []) {
  const lines = [];
  if (hubEntry) lines.push(`hub ${hubEntry.version} ${hubEntry.protocol ?? 1}`);
  for (const peer of peerEntries) {
    lines.push(`${peer.slot} ${peer.version} ${peer.protocol ?? 1}`);
  }
  writeFileSync(join(directory, '.versions'), lines.join('\n') + (lines.length ? '\n' : ''));
}

function readExpectedVersion() {
  const asm = readFileSync(resolve('build/version.asm'), 'utf8');
  const str = label => {
    const m = asm.match(new RegExp(`^${label}:\\s+byte\\s+"([^"]*)"`, 'm'));
    assert(m, `missing ${label} in build/version.asm`);
    return m[1];
  };
  const pm = asm.match(/movi @val,\s*(\d+)/);
  assert(pm, 'missing protocol in build/version.asm');
  return {
    version: str('full_str'),
    semver: str('semver_str'),
    commit: str('commit_str'),
    protocol: Number(pm[1])
  };
}

const expectedVersion = readExpectedVersion();

async function stopServer(child) {
  if (child.exitCode !== null || child.signalCode !== null) return;
  child.kill('SIGTERM');
  await Promise.race([once(child, 'exit'), new Promise(resolvePromise => setTimeout(resolvePromise, 2000))]);
  if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
}

cli('road', 'init', id);

// --version / -V / version print version and exit 0 without password or road.db.
{
  const empty = mkdtempSync(join(tmpdir(), 'road-ver-'));
  try {
    for (const flag of ['--version', '-V', 'version']) {
      const res = spawnSync(dashboard, [flag], { cwd: empty, encoding: 'utf8', timeout: 5000 });
      assert.equal(res.error, undefined, flag);
      assert.equal(res.status, 0, flag);
      assert.equal(res.stderr, '', flag);
      assert.equal(res.stdout, `silphroad-dashboard ${expectedVersion.version} (protocol ${expectedVersion.protocol})\n`, flag);
    }
  } finally {
    rmSync(empty, { recursive: true });
  }
}

// Startup validates arguments, password and existing Road state before listening.
expectStartupFailure([], password);
expectStartupFailure([origin, hub, hubKey, '0'], 'short');
expectStartupFailure([origin, hub, hubKey, '0'], 'x'.repeat(31));
expectStartupFailure([origin, hub, hubKey, '0'], 'x'.repeat(1025));
expectStartupFailure([origin, hub, hubKey, '0'], 'x'.repeat(16) + ' ' + 'x'.repeat(16));
expectStartupFailure(['http://road.example.com', hub, hubKey, '0'], password);
expectStartupFailure(['https://road.example.com/', hub, hubKey, '0'], password);
expectStartupFailure([origin, '224.0.0.1:51800', hubKey, '0'], password);
expectStartupFailure([origin, '192.0.2.1:0', hubKey, '0'], password);
expectStartupFailure([origin, hub, zeroKey, '0'], password);
expectStartupFailure([origin, hub, 'not-a-key', '0'], password);
expectStartupFailure([origin, hub, hubKey, '65536'], password);
expectStartupFailure([origin, hub, hubKey, 'not-a-port'], password);
{
  const empty = mkdtempSync(join(tmpdir(), 'road-missing-'));
  try {
    expectStartupFailure([origin, hub, hubKey, '0'], password, empty);
  } finally {
    rmSync(empty, { recursive: true });
  }
}

const server = spawn(dashboard, [origin, hub, hubKey, '0'], { cwd, stdio: ['pipe', 'pipe', 'pipe'] });
server.stdin.end(password);
let stdout = '';
let stderr = '';
server.stdout.on('data', chunk => { stdout += chunk; });
server.stderr.on('data', chunk => { stderr += chunk; });
let base;
try {
  const listening = await new Promise((resolvePromise, reject) => {
    let buffer = '';
    const timer = setTimeout(
      () => reject(new Error(`dashboard did not report listening; stdout=${JSON.stringify(stdout)} stderr=${JSON.stringify(stderr)}`)),
      5000
    );
    const onData = chunk => {
      buffer += chunk;
      const newline = buffer.indexOf('\n');
      if (newline !== -1) {
        clearTimeout(timer);
        server.stdout.off('data', onData);
        server.off('exit', onExit);
        resolvePromise(buffer.slice(0, newline));
      }
    };
    const onExit = code => {
      clearTimeout(timer);
      server.stdout.off('data', onData);
      reject(new Error(`dashboard exited with ${code}; stdout=${JSON.stringify(stdout)} stderr=${JSON.stringify(stderr)}`));
    };
    server.stdout.on('data', onData);
    server.once('exit', onExit);
  });
  assert.match(listening, /^Listening on 127\.0\.0\.1:[1-9]\d{0,4}$/);
  assert(Number(listening.split(':').at(-1)) <= 65535);
  assert.equal(stderr, '', 'dashboard must start without stderr output');
  base = 'http://' + listening.slice('Listening on '.length);

  let sessionCookie = '';
  let csrfToken = '';

  async function raw(path, { method = 'GET', headers = {}, body, sendAuth = true, sendCsrf = true, originHeader = origin } = {}) {
    const requestHeaders = {};
    if (sendAuth && sessionCookie) requestHeaders.Cookie = sessionCookie;
    if (sendAuth && sendCsrf && csrfToken && method !== 'GET' && method !== 'HEAD') {
      requestHeaders['X-CSRF-Token'] = csrfToken;
    }
    Object.assign(requestHeaders, headers);
    if (originHeader !== undefined) requestHeaders.Origin = originHeader;
    const res = await fetch(base + path, { method, headers: requestHeaders, body, redirect: 'manual' });
    const buffer = Buffer.from(await res.arrayBuffer());
    const text = buffer.toString('utf8');
    let json;
    try { json = text ? JSON.parse(text) : undefined; } catch { json = undefined; }
    return { status: res.status, headers: res.headers, buffer, text, json };
  }

  async function login(username = 'admin', pw = password) {
    const res = await raw('/api/login', {
      method: 'POST',
      sendAuth: false,
      sendCsrf: false,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username, password: pw })
    });
    checkSecurityHeaders(res);
    return res;
  }

  async function api(op, data, status = 200, options = {}) {
    const res = await raw('/api/' + op, {
      method: data === undefined ? 'GET' : 'POST',
      headers: data === undefined ? {} : { 'Content-Type': 'application/json' },
      body: data === undefined ? undefined : JSON.stringify(data),
      ...options
    });
    assert.equal(res.status, status, `${op} ${JSON.stringify(data)} -> ${res.status} ${res.text}`);
    checkSecurityHeaders(res);
    assert.match(res.headers.get('content-type') || '', /^application\/json\b/);
    if (status >= 400) {
      assert.equal(typeof res.json?.error, 'string');
      assert(res.json.error.length > 0);
    } else {
      assert.notEqual(res.json, undefined);
    }
    return res.json;
  }

  // Public static shell, fonts, installer and client binary load without authentication.
  for (const [path, type] of [
    ['/', 'text/html'],
    ['/style.css', 'text/css'],
    ['/app.js', 'text/javascript'],
    ['/install.sh', 'text/plain'],
    ['/silphroad-linux-x86_64', 'application/octet-stream']
  ]) {
    const res = await raw(path, { sendAuth: false });
    assert.equal(res.status, 200, path);
    assert.equal(res.headers.get('content-type'), type, path);
    checkSecurityHeaders(res);
  }
  const css = await raw('/style.css', { sendAuth: false });
  const fonts = [...css.text.matchAll(/url\("([^"]+\.woff2)"\)/g)];
  assert.equal(fonts.length, 4);
  for (const [, path] of fonts) {
    const res = await raw(path, { sendAuth: false });
    assert.equal(res.status, 200, path);
    assert.equal(res.headers.get('content-type'), 'font/woff2');
    assert.equal(res.buffer.toString('ascii', 0, 4), 'wOF2');
    checkSecurityHeaders(res);
  }

  const install = await raw('/install.sh', { sendAuth: false });
  assert.deepEqual(install.buffer, readFileSync(resolve('dashboard/install.sh')));
  const client = await raw('/silphroad-linux-x86_64', { sendAuth: false });
  assert.deepEqual(client.buffer, readFileSync(bin));
  const installHash = createHash('sha256').update(install.buffer).digest('hex');
  const clientHash = createHash('sha256').update(client.buffer).digest('hex');
  assert.notEqual(installHash, clientHash);

  // Public unauthenticated /version.json endpoint matches build/version.asm and client binary hash.
  {
    const verRes = await raw('/version.json', { sendAuth: false });
    assert.equal(verRes.status, 200);
    assert.equal(verRes.headers.get('content-type'), 'application/json');
    checkSecurityHeaders(verRes);
    assert.deepEqual(verRes.json, {
      version: expectedVersion.version,
      semver: expectedVersion.semver,
      commit: expectedVersion.commit,
      protocol: expectedVersion.protocol,
      linux_x86_64: {
        url: '/silphroad-linux-x86_64',
        sha256: clientHash
      }
    });
    assert.equal((await raw('/version.json', { method: 'POST', sendAuth: false, headers: { 'Content-Type': 'application/json' }, body: '{}' })).status, 404);
    assert.equal((await raw('/version.json?v=1', { sendAuth: false })).status, 404);
    assert.equal((await raw('/version.json', { sendAuth: false, originHeader: 'https://evil.example' })).status, 403);
  }

  // Unauthenticated session check and rejection of HTTP Basic Auth / bad cookies / evil origins.
  {
    const sess = await raw('/api/session', { sendAuth: false });
    assert.equal(sess.status, 200);
    checkSecurityHeaders(sess);
    assert.deepEqual(sess.json, { authenticated: false });
  }
  const basicHeader = 'Basic ' + Buffer.from('admin:' + password).toString('base64');
  for (const headers of [
    {},
    { Authorization: basicHeader },
    { Cookie: '__Host-silph_session=' + '0'.repeat(64) },
    { Cookie: 'silph_session=' + 'a'.repeat(64) },
    { Cookie: '__Host-silph_session_extra=' + 'a'.repeat(64) }
  ]) {
    const res = await raw('/api/road', { sendAuth: false, headers });
    assert.equal(res.status, 401, JSON.stringify(headers));
    checkSecurityHeaders(res);
    assert.equal(typeof res.json?.error, 'string');
  }
  assert.equal((await raw('/install.sh', { sendAuth: false, originHeader: 'https://evil.example' })).status, 403);
  assert.equal((await raw('/api/login', {
    method: 'POST', sendAuth: false, originHeader: 'https://evil.example',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: 'admin', password })
  })).status, 403);

  // Login validation and failure handling.
  assert.equal((await raw('/api/login', {
    method: 'POST', sendAuth: false, headers: { 'Content-Type': 'text/plain' },
    body: JSON.stringify({ username: 'admin', password })
  })).status, 415);
  for (const body of ['', '{}', '{"username":"admin"}', '{"username":"","password":"x"}', '{"username":"admin","password":"x","extra":1}']) {
    const res = await raw('/api/login', {
      method: 'POST', sendAuth: false, headers: { 'Content-Type': 'application/json' }, body
    });
    assert.equal(res.status, 400, body);
  }
  assert.equal((await login('admin', 'wrong-password')).status, 401);
  assert.equal((await login('root', password)).status, 401);

  // Successful login issues __Host-silph_session with Secure/HttpOnly/SameSite=Strict + CSRF token.
  {
    const res = await login();
    assert.equal(res.status, 200, res.text);
    assert.equal(res.json?.authenticated, true);
    assert.equal(res.json?.username, 'admin');
    assert.match(res.json?.csrf || '', /^[0-9a-f]{64}$/);
    const sc = res.headers.get('set-cookie') || '';
    const match = sc.match(/^__Host-silph_session=([0-9a-f]{64}); Path=\/; HttpOnly; SameSite=Strict; Secure$/);
    assert(match, `unexpected Set-Cookie: ${sc}`);
    sessionCookie = '__Host-silph_session=' + match[1];
    csrfToken = res.json.csrf;
  }

  // Authenticated session check and sibling cookies work.
  {
    const sess = await raw('/api/session', {
      sendAuth: false,
      headers: { Cookie: 'other=1; ' + sessionCookie + '; tail=2' }
    });
    assert.equal(sess.status, 200);
    assert.deepEqual(sess.json, { authenticated: true, username: 'admin', csrf: csrfToken });
  }

  // Origin check and CSRF enforcement.
  assert.equal((await raw('/api/road', { originHeader: 'https://evil.example' })).status, 403);
  assert.equal((await raw('/api/road', { originHeader: origin })).status, 200);
  assert.equal((await raw('/api/road', { originHeader: undefined })).status, 200);
  assert.equal((await raw('/api/policy', {
    method: 'POST', sendCsrf: false, headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ policy: 'all' })
  })).status, 403);
  assert.equal((await raw('/api/policy', {
    method: 'POST', sendCsrf: false,
    headers: { 'Content-Type': 'application/json', 'X-CSRF-Token': '0'.repeat(64) },
    body: JSON.stringify({ policy: 'all' })
  })).status, 403);
  assert.equal((await raw('/api/logout', {
    method: 'POST', sendCsrf: false, headers: { 'Content-Type': 'application/json' }, body: '{}'
  })).status, 403);

  // A partial request and another process holding the Road lock must not block downloads.
  const stalled = connect(Number(new URL(base).port), '127.0.0.1');
  await once(stalled, 'connect');
  stalled.write('GET / HTTP/1.1\r\n');
  const holder = spawn('flock', ['.', 'sh', '-c', 'echo locked; read release'], { cwd });
  try {
    await once(holder.stdout, 'data');
    const busy = await fetch(base + '/api/road', { headers: { Cookie: sessionCookie }, signal: AbortSignal.timeout(2000) });
    assert.equal(busy.status, 503);
    assert.equal(busy.headers.get('retry-after'), '1');
    assert.equal((await raw('/install.sh', { sendAuth: false })).status, 200);
  } finally {
    stalled.destroy();
    holder.stdin.end('release\n');
    await once(holder, 'exit');
  }

  for (const path of ['/road.db', '/index.html', '/fonts/nope.woff2', '/api/road/']) {
    const res = await raw(path);
    assert.equal(res.status, 404, path);
    checkSecurityHeaders(res);
    assert.equal(typeof res.json?.error, 'string');
  }

  let version = 1;
  async function checkVersion() {
    const snapshot = await api('road');
    assert.equal(snapshot.version, String(version));
    return snapshot;
  }
  async function write(op, data, status = 200) {
    const result = await api(op, data, status);
    if (status === 200) version += 1;
    return result;
  }
  function checkInvite(result, slot, currentVersion) {
    assert.deepEqual(Object.keys(result).sort(), ['command', 'invitation']);
    assert.match(result.invitation, /^[A-Za-z0-9+/]{43}=$/);
    assert(!result.command.includes(result.invitation));
    assert(result.command.includes(`echo "${installHash}  $f" | sha256sum -c -`));
    assert(result.command.includes(`sh "$f" ${origin} ${clientHash} ${hub} ${hubKey} ${id} ${currentVersion} ${slot}'`));
    execFileSync('sh', ['-n', '-c', result.command]);
  }
  function checkMap(encoded, expected) {
    const record = Buffer.from(encoded, 'base64');
    assert.equal(record.length, 160);
    assert.equal(record.readUInt32LE(0), 0x314d5253);
    assert.equal(record.readUInt32LE(4), crc32(record.subarray(8)));
    assert.equal(record.readBigUInt64LE(8), expected.roadId);
    assert.equal(record.readBigUInt64LE(16), expected.version);
    const expires = Number(record.readBigUInt64LE(24));
    const now = Math.floor(Date.now() / 1000);
    assert(expires >= now + expected.ttl - 3 && expires <= now + expected.ttl + 3, `map expiry ${expires}`);
    assert.equal(record[32], expected.dial ? 1 : 0);
    assert.deepEqual([...record.subarray(34, 38)], expected.ours.split('.').map(Number));
    assert.equal(record.readUInt16LE(50), 0);
    assert.equal(record[52], 4);
    assert.deepEqual([...record.subarray(54, 58)], expected.theirs.split('.').map(Number));
    assert.equal(record.readUInt16LE(70), 0);
    assert.equal(record[72], 4);
    assert.deepEqual([...record.subarray(74, 78)], expected.endpoint.split(':')[0].split('.').map(Number));
    assert.equal(record.readUInt16LE(90), Number(expected.endpoint.split(':')[1]));
    assert.equal(record[92], 4);
    assert.equal(record.subarray(94, 126).toString('base64'), expected.localKey);
    assert.equal(record.subarray(126, 158).toString('base64'), expected.peerKey);
  }

  // Initial snapshot + ETag / 304 Not Modified checks.
  const initialRes = await raw('/api/road');
  assert.equal(initialRes.status, 200);
  checkSecurityHeaders(initialRes);
  const initialEtag = initialRes.headers.get('etag');
  assert.match(initialEtag || '', /^"[0-9a-f]{16}"$/);
  const initial = initialRes.json;
  assert.equal(typeof initial.now, 'number');
  assert(initial.now > 1700000000);
  const { now: _initialNow, ...initialCore } = initial;
  assert.deepEqual(initialCore, {
    id, version: '1', hub, hub_key: hubKey,
    software_version: expectedVersion.version,
    protocol: expectedVersion.protocol,
    client_sha256: clientHash,
    hub_online: false, presence_fresh: false, policy: 'manual',
    members: [], invited: [0, 1]
  });

  // Strong, weak and wildcard If-None-Match all yield 304 Not Modified even across second boundaries.
  await new Promise(r => setTimeout(r, 1100));
  for (const inm of [initialEtag, 'W/' + initialEtag, '*']) {
    const notMod = await raw('/api/road', { headers: { 'If-None-Match': inm } });
    assert.equal(notMod.status, 304, inm);
    assert.equal(notMod.headers.get('etag'), initialEtag);
    assert.equal(notMod.buffer.length, 0);
    checkSecurityHeaders(notMod);
  }
  assert.equal((await raw('/api/road', { headers: { 'If-None-Match': '"0000000000000000"' } })).status, 200);

  // Malformed fields and bodies must be rejected without changing state.
  for (const slot of [254, 255, -1, '0', null, true, {}, [], 0.5]) await api('invite', { slot }, 400);
  for (const body of [
    '', ' ', '{', 'not json', '[]', 'null', 'true', '"slot"', '{"slot":200} trailing',
    '{"slot":00}', '{"slot":0x10}', '{"slot":1,"slot":2}',
    '{"slot":200,"extra":1}', '{"peer":200}', '{}',
    '{"slot":200,}', '{"slot": 2O0}', '{"slot":"200"}', '{"slot":null}', '{"slot":200}{}'
  ]) {
    const res = await raw('/api/invite', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body });
    assert.equal(res.status, 400, `body ${JSON.stringify(body)} -> ${res.status} ${res.text}`);
    assert.equal(typeof res.json?.error, 'string');
  }
  for (const contentType of ['text/plain', 'application/JSON', 'application/x-www-form-urlencoded']) {
    const res = await raw('/api/invite', { method: 'POST', headers: { 'Content-Type': contentType }, body: '{"slot":200}' });
    assert.equal(res.status, 415, contentType);
    assert.equal(typeof res.json?.error, 'string');
  }
  for (const [method, path] of [['POST', '/api/unknown'], ['GET', '/api/invite'], ['PUT', '/api/road'], ['DELETE', '/api/invite']]) {
    const res = await raw(path, { method, headers: method === 'POST' || method === 'PUT' ? { 'Content-Type': 'application/json' } : {}, body: method === 'POST' || method === 'PUT' ? '{}' : undefined });
    assert.equal(res.status, 404, `${method} ${path}`);
    assert.equal(typeof res.json?.error, 'string');
  }
  for (const badPolicy of [{ policy: 'auto' }, { policy: '' }, { policy: true }, { policy: 'all', extra: 1 }, {}]) {
    await api('policy', badPolicy, 400);
  }

  const validKey = key();
  for (const public_key of [
    '', 'A'.repeat(43), 'A'.repeat(44), zeroKey,
    'A'.repeat(42) + '==', 'A'.repeat(42) + 'B=', 'A'.repeat(41) + 'B==',
    validKey.slice(0, -1), validKey + '=', '=' + validKey.slice(0, 43),
    '!' + validKey.slice(1), ' '.repeat(43) + '=', null, 1, {}
  ]) {
    await api('approve', { slot: 0, public_key }, 400);
    await api('remove', { slot: 0, public_key }, 400);
  }
  await api('approve', { slot: 0, public_key: validKey }, 409);
  await api('remove', { slot: 0, public_key: validKey }, 409);

  for (const endpoint of [
    '', '192.0.2.2', '192.0.2.2:', '192.0.2.2:0', '192.0.2.2:65536',
    '0.0.0.0:51820', '224.0.0.0:51820', '255.255.255.255:51820',
    '01.2.3.4:1', '192.0.2.02:1', '192.0.2.2:01', '192.0.2.2:051820',
    '[::1]:51820', '::1:51820', '192.0.2.2:+1', '192.0.2.2:1e3',
    '192.0.2.2:51820 ', ' 192.0.2.2:51820', '192.0.2.2:51820\n',
    '192.0.2.2.3:51820', '192.0.2:51820', '192.0.2.2:51820x'
  ]) {
    await api('enroll', { slot: 60, public_key: validKey, invitation: validKey, endpoint }, 400);
  }
  for (const pair of [
    { slot: 0, peer: 0 }, { slot: 0, peer: 254 }, { slot: 254, peer: 0 },
    { slot: -1, peer: 0 }, { slot: 0, peer: -1 }, { slot: 0, peer: '1' },
    { slot: 0, peer: null }, { slot: 0, peer: 1, extra: 1 }, { slot: 0 }, { peer: 1 }
  ]) {
    await api('grant', pair, 400);
    await api('revoke', pair, 400);
  }
  for (const ttl of [0, -1, 1.5, '60', null, true, 9007199254740992, 0.1]) {
    await api('map', { slot: 0, peer: 1, ttl }, 400);
  }
  {
    const { now: _n, ...afterBad } = await checkVersion();
    assert.deepEqual(afterBad, initialCore);
  }

  // Policy toggle works and bumps version.
  await write('policy', { policy: 'all' });
  assert.equal((await checkVersion()).policy, 'all');
  await write('policy', { policy: 'manual' });
  assert.equal((await checkVersion()).policy, 'manual');

  // Invitation replacement, enrollment retries, approval and directed permissions.
  const k0 = key();
  const k1 = key();
  const k200 = key();
  const k253 = key();

  const inv200a = await write('invite', { slot: 200 });
  checkInvite(inv200a, 200, version);
  const inv200b = await write('invite', { slot: 200 });
  checkInvite(inv200b, 200, version);
  assert.notEqual(inv200a.invitation, inv200b.invitation);
  await api('enroll', { slot: 200, public_key: k200, invitation: inv200a.invitation, endpoint: '192.0.2.10:51820' }, 409);
  await checkVersion();
  await write('enroll', { slot: 200, public_key: k200, invitation: inv200b.invitation, endpoint: '192.0.2.10:51820' });
  let snapshot = await checkVersion();
  assert.deepEqual(snapshot.members, [{
    slot: 200, approved: false, connected: false, public_key: k200, endpoint: '192.0.2.10:51820', grants: []
  }]);

  const inv0 = await write('invite', { slot: 0 });
  checkInvite(inv0, 0, version);
  await api('enroll', { slot: 0, public_key: k0, invitation: inv0.invitation, endpoint: '0.0.0.0:1' }, 400);
  await checkVersion();
  await write('enroll', { slot: 0, public_key: k0, invitation: inv0.invitation, endpoint: '192.0.2.2:51820' });
  await api('approve', { slot: 0, public_key: k1 }, 409);
  await api('approve', { slot: 5, public_key: k0 }, 409);
  await write('approve', { slot: 0, public_key: k0 });
  await api('approve', { slot: 0, public_key: k0 }, 409);
  await checkVersion();

  const inv1 = await write('invite', { slot: 1 });
  checkInvite(inv1, 1, version);
  await api('enroll', { slot: 1, public_key: k0, invitation: inv1.invitation, endpoint: '192.0.2.3:51820' }, 409);
  snapshot = await checkVersion();
  assert(snapshot.invited.includes(1));
  await write('enroll', { slot: 1, public_key: k1, invitation: inv1.invitation, endpoint: '192.0.2.3:51820' });
  await api('invite', { slot: 0 }, 409);
  await checkVersion();

  await write('grant', { slot: 0, peer: 1 });
  snapshot = await checkVersion();
  assert.deepEqual(snapshot.members.find(m => m.slot === 0).grants, [1]);
  assert.deepEqual(snapshot.members.find(m => m.slot === 1).grants, []);
  await api('grant', { slot: 0, peer: 1 }, 409);
  await api('map', { slot: 0, peer: 1, ttl: 60 }, 409);
  await api('map', { slot: 1, peer: 0, ttl: 60 }, 409);
  await write('approve', { slot: 1, public_key: k1 });
  await write('grant', { slot: 1, peer: 0 });

  // Live .presence integration reflects hub_online, presence_fresh and per-member connected.
  writePresence(cwd, version, [0, 200]);
  writeVersions(cwd, { version: '0.1.0-hub', protocol: 1 }, [
    { slot: 0, version: '0.1.0-peer0', protocol: 1 },
    { slot: 1, version: '0.1.0-peer1', protocol: 1 },
    { slot: 200, version: '0.1.0-pending', protocol: 1 }
  ]);
  const liveRes = await raw('/api/road');
  assert.equal(liveRes.status, 200);
  const liveEtag1 = liveRes.headers.get('etag');
  assert.match(liveEtag1 || '', /^"[0-9a-f]{16}"$/);
  const liveSnap = liveRes.json;
  assert.equal(liveSnap.version, String(version));
  assert.equal(liveSnap.hub_online, true);
  assert.equal(liveSnap.presence_fresh, true);
  assert.equal(liveSnap.hub_version, '0.1.0-hub');
  assert.equal(liveSnap.members.find(m => m.slot === 0).connected, true);
  assert.equal(liveSnap.members.find(m => m.slot === 0).version, '0.1.0-peer0');
  assert.equal(liveSnap.members.find(m => m.slot === 1).connected, false);
  assert.equal(liveSnap.members.find(m => m.slot === 1).version, undefined);
  // Unapproved slots never report connected or version even if marked in .presence / .versions.
  assert.equal(liveSnap.members.find(m => m.slot === 200).connected, false);
  assert.equal(liveSnap.members.find(m => m.slot === 200).version, undefined);

  // Updating a peer's version in .versions invalidates ETag.
  assert.equal((await raw('/api/road', { headers: { 'If-None-Match': liveEtag1 } })).status, 304);
  writeVersions(cwd, { version: '0.1.0-hub', protocol: 1 }, [
    { slot: 0, version: '0.2.0-peer0', protocol: 1 }
  ]);
  const updatedVerRes = await raw('/api/road', { headers: { 'If-None-Match': liveEtag1 } });
  assert.equal(updatedVerRes.status, 200);
  assert.notEqual(updatedVerRes.headers.get('etag'), liveEtag1);
  assert.equal(updatedVerRes.json.members.find(m => m.slot === 0).version, '0.2.0-peer0');

  // When hub is offline, stale .versions entries are omitted.
  rmSync(join(cwd, '.presence'));
  const offlineSnap = await checkVersion();
  assert.equal(offlineSnap.hub_online, false);
  assert.equal(offlineSnap.hub_version, undefined);
  assert.equal(offlineSnap.members.find(m => m.slot === 0).version, undefined);
  writePresence(cwd, version, [0, 200]);

  const mapsVersion = version;
  const { map: map01 } = await api('map', { slot: 0, peer: 1, ttl: 60 });
  checkMap(map01, {
    roadId: BigInt(id), version: BigInt(mapsVersion), ttl: 60, dial: false,
    ours: '10.10.0.1', theirs: '10.10.0.2', endpoint: '192.0.2.3:51820', localKey: k0, peerKey: k1
  });
  await checkVersion();
  const { map: map10 } = await api('map', { slot: 1, peer: 0, ttl: 60 });
  checkMap(map10, {
    roadId: BigInt(id), version: BigInt(mapsVersion), ttl: 60, dial: true,
    ours: '10.10.0.2', theirs: '10.10.0.1', endpoint: '192.0.2.2:51820', localKey: k1, peerKey: k0
  });

  const inv253 = await write('invite', { slot: 253 });
  checkInvite(inv253, 253, version);
  await write('enroll', { slot: 253, public_key: k253, invitation: inv253.invitation, endpoint: '223.255.255.255:65535' });
  await write('grant', { slot: 0, peer: 253 });
  await api('map', { slot: 0, peer: 253, ttl: 30 }, 409);
  await write('approve', { slot: 253, public_key: k253 });
  const { map: map253 } = await api('map', { slot: 0, peer: 253, ttl: 30 });
  checkMap(map253, {
    roadId: BigInt(id), version: BigInt(version), ttl: 30, dial: false,
    ours: '10.10.0.1', theirs: '10.10.0.254', endpoint: '223.255.255.255:65535', localKey: k0, peerKey: k253
  });

  // Device removal enforces public_key match and clears grants.
  await api('remove', { slot: 200, public_key: k0 }, 409);
  await write('remove', { slot: 200, public_key: k200 });
  assert.equal((await checkVersion()).members.find(m => m.slot === 200), undefined);

  async function streamed(size) {
    const json = JSON.stringify({ slot: 0, peer: 253, ttl: 60 });
    async function* chunks() {
      yield json.slice(0, 7);
      yield json.slice(7).padEnd(size - 7);
    }
    return fetch(base + '/api/map', {
      method: 'POST',
      headers: { Cookie: sessionCookie, 'X-CSRF-Token': csrfToken, 'Content-Type': 'application/json' },
      body: chunks(),
      duplex: 'half'
    });
  }
  assert.equal((await streamed(4096)).status, 200);
  assert.equal((await streamed(4097)).status, 413);

  // Exactly 4096 bytes is accepted; one byte more is rejected.
  const body4096 = '{"slot":202}' + ' '.repeat(4096 - '{"slot":202}'.length);
  const response4096 = await raw('/api/invite', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: body4096 });
  assert.equal(response4096.status, 200, response4096.text);
  checkInvite(response4096.json, 202, version + 1);
  version += 1;
  const body4097 = '{"slot":203}' + ' '.repeat(4097 - '{"slot":203}'.length);
  const response4097 = await raw('/api/invite', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: body4097 });
  assert.equal(response4097.status, 413, response4097.text);
  assert.equal(typeof response4097.json?.error, 'string');
  await checkVersion();

  await write('revoke', { slot: 0, peer: 1 });
  await api('map', { slot: 0, peer: 1, ttl: 60 }, 409);
  const { map: map10AfterRevoke } = await api('map', { slot: 1, peer: 0, ttl: 60 });
  checkMap(map10AfterRevoke, {
    roadId: BigInt(id), version: BigInt(version), ttl: 60, dial: true,
    ours: '10.10.0.2', theirs: '10.10.0.1', endpoint: '192.0.2.2:51820', localKey: k1, peerKey: k0
  });
  await write('revoke', { slot: 1, peer: 0 });
  await api('map', { slot: 1, peer: 0, ttl: 60 }, 409);
  await api('revoke', { slot: 0, peer: 1 }, 409);

  const finalRoad = await checkVersion();
  assert.equal(finalRoad.id, id);
  assert.equal(finalRoad.hub, hub);
  assert.equal(finalRoad.hub_key, hubKey);
  assert.deepEqual(finalRoad.members.map(member => member.slot), [0, 1, 253]);
  assert.deepEqual(finalRoad.invited, [202]);
  for (const member of finalRoad.members) {
    assert.equal(member.approved, true);
    assert.deepEqual(member.grants, member.slot === 0 ? [253] : []);
  }

  // A damaged Road record surfaces as a coordinator failure and recovers when restored.
  const roadFile = join(cwd, 'road.db');
  const backup = readFileSync(roadFile);
  try {
    writeFileSync(roadFile, 'corrupt');
    const failed = await raw('/api/road');
    assert.equal(failed.status, 500);
    assert.equal(typeof failed.json?.error, 'string');
  } finally {
    writeFileSync(roadFile, backup);
  }
  assert.equal((await checkVersion()).version, String(version));

  // Logout invalidates the session and clears the cookie.
  {
    const out = await raw('/api/logout', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
    assert.equal(out.status, 200);
    assert.deepEqual(out.json, { authenticated: false });
    const sc = out.headers.get('set-cookie') || '';
    assert.equal(sc, '__Host-silph_session=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict; Secure');
    assert.equal((await raw('/api/road')).status, 401);
    assert.deepEqual((await raw('/api/session')).json, { authenticated: false });
  }

  // Login brute-force lockout triggers 429 after 8 consecutive failures.
  for (let i = 0; i < 8; i += 1) {
    const fail = await login('admin', 'wrong-attempt-' + String(i));
    assert.equal(fail.status, 401, `attempt ${i}`);
  }
  const locked = await login('admin', password);
  assert.equal(locked.status, 429);
  assert(Number(locked.headers.get('retry-after')) > 0);
  checkSecurityHeaders(locked);

  assert.equal(stdout, `${listening}\n`, 'dashboard must only print the listening line to stdout');
  console.log('PASS: session auth, CSRF, ETag, version.json, --version, live presence/.versions, downloads, validation, enrollment, permissions, removal, policy and lockout');
} finally {
  await stopServer(server);
  rmSync(cwd, { recursive: true });
}
