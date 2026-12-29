import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { once } from 'node:events';
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { syncBuiltinESMExports } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { crc32, deflateSync } from 'node:zlib';
import { listenForFeedback } from './feedback-receiver.mjs';

const mib = 1024 ** 2;
const bug = { type: 'bug', message: 'Synthetic failure', images: [] };

function chunk(name, data = Buffer.alloc(0)) {
  const bytes = Buffer.alloc(12 + data.length);
  bytes.writeUInt32BE(data.length);
  bytes.write(name, 4);
  data.copy(bytes, 8);
  bytes.writeUInt32BE(crc32(bytes.subarray(4, -4)), bytes.length - 4);
  return bytes;
}

function png(extra = [], pixels = [0, 255, 0, 0], width = 1, color = 2) {
  const header = Buffer.from('00000001000000010802000000', 'hex');
  header.writeUInt32BE(width);
  header[9] = color;
  return Buffer.concat([
    Buffer.from('89504e470d0a1a0a', 'hex'), chunk('IHDR', header), ...extra,
    chunk('IDAT', deflateSync(Buffer.from(pixels))), chunk('IEND'),
  ]);
}

async function receiver(t, prepare) {
  const root = mkdtempSync(join(tmpdir(), 'feedback-'));
  const directory = join(root, 'reports');
  let now = Date.now();
  prepare?.(directory, now);
  const server = listenForFeedback(directory, 0, () => now);
  await once(server, 'listening');
  t.after(async () => {
    await new Promise(resolve => server.close(resolve));
    rmSync(root, { recursive: true, force: true });
  });
  const { address, port } = server.address();
  assert.equal(address, '127.0.0.1');
  function send(body, { method = 'POST', path = '/feedback', headers, localAddress } = {}) {
    return new Promise((resolve, reject) => {
      const req = request({
        host: address, port, path, method, localAddress, agent: false,
        headers: { 'content-type': 'application/json; charset=utf-8', ...headers },
      }, async res => {
        let reply = '';
        for await (const part of res) reply += part;
        resolve([res.statusCode, reply]);
      });
      req.on('error', reject);
      req.end(typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body));
    });
  }
  return { directory, send, server, port, now, advance(ms) { now += ms; } };
}

test('a lost reply can be retried without replacing the report or extending retention', async t => {
  const { directory, send, server, advance } = await receiver(t);
  const key = '0123456789abcdef'.repeat(2);
  const options = { headers: { 'Idempotency-Key': key } };
  server.once('request', (_, res) => {
    res.end = () => res.destroy();
  });
  await assert.rejects(send(bug, options), { code: 'ECONNRESET' });
  const files = readdirSync(directory);
  assert.equal(files.length, 1);
  assert.ok(!files[0].includes(key));
  advance(60000);
  const reordered = { images: [], message: bug.message, type: 'bug' };
  assert.deepEqual(await send(reordered, options), [201, '{"ok":true}']);
  assert.deepEqual(await send({ ...bug, log: 'different' }, options), [409, '{"ok":false}']);
  assert.deepEqual(readdirSync(directory), files);
  assert.deepEqual(JSON.parse(readFileSync(join(directory, files[0]), 'utf8')), bug);
  advance(30 * 86400000 - 60000);
  assert.equal((await send({ ...bug, log: 'different' }, options))[0], 201);
  assert.equal(readdirSync(directory).length, 1);
});

test('only 32 lowercase hexadecimal digits are accepted and retries count against the limit', async t => {
  const { send, directory } = await receiver(t);
  const submit = key => send(bug, { headers: { 'Idempotency-Key': key } });
  for (const key of ['', 'a'.repeat(31), 'A'.repeat(32)]) assert.equal((await submit(key))[0], 400);
  const valid = 'a'.repeat(32);
  assert.equal((await submit(valid))[0], 201);
  assert.equal((await submit(valid))[0], 201);
  assert.equal((await submit(valid))[0], 429);
  assert.equal(readdirSync(directory).length, 1);
});

test('receipt preserves only submitted fields and strips PNG metadata for both report types', async t => {
  const { send, directory, advance } = await receiver(t);
  const image = png([chunk('tEXt', Buffer.from('Location\0private'))]).toString('base64');
  const expected = [];
  for (const type of ['bug', 'feature']) {
    for (let count = 0; count <= 4; count++) {
      const report = { type, message: type + count, images: Array(count).fill(image) };
      if (count % 2) report.email = 'reply@example.invalid';
      if (count >= 2) report.log = 'synthetic log';
      assert.deepEqual(await send(report), [201, '{"ok":true}']);
      expected.push({ ...report, images: Array(count).fill(png().toString('base64')) });
    }
    advance(60000);
  }
  assert.equal(statSync(directory).mode & 0o077, 0);
  const reports = readdirSync(directory).map(name => {
    const file = join(directory, name);
    assert.equal(statSync(file).mode & 0o077, 0);
    return JSON.parse(readFileSync(file, 'utf8'));
  });
  assert.deepEqual(reports.sort((a, b) => a.message.localeCompare(b.message)), expected);
});

test('indexed PNGs must refer to real palette entries after reversing the row filter', async t => {
  const { send } = await receiver(t);
  const palette = chunk('PLTE', Buffer.from([255, 0, 0, 0, 255, 0]));
  const indexed = delta => png([palette], [1, 1, delta], 2, 3).toString('base64');
  assert.equal((await send({ ...bug, images: [indexed(255)] }))[0], 201);
  assert.equal((await send({ ...bug, images: [indexed(1)] }))[0], 400);
});

test('RGB transparency samples must fit the PNG bit depth', async t => {
  const { send, directory } = await receiver(t);
  for (const channel of [0, 2, 4]) {
    const samples = Buffer.alloc(6);
    samples.writeUInt16BE(256, channel);
    const image = png([chunk('tRNS', samples)]).toString('base64');
    assert.equal((await send({ ...bug, images: [image] }))[0], 400);
  }
  assert.deepEqual(readdirSync(directory), []);
  const valid = png([chunk('tRNS', Buffer.from('00ff00ff00ff', 'hex'))]).toString('base64');
  assert.equal((await send({ ...bug, images: [valid] }))[0], 201);
});

test('invalid requests leave no report or reflected content', async t => {
  const { send, directory, advance } = await receiver(t);
  assert.equal((await send('', { method: 'GET' }))[0], 405);
  assert.equal((await send(bug, { path: '/other' }))[0], 404);
  assert.equal((await send(bug, { headers: { 'content-type': 'text/plain' } }))[0], 415);
  const damaged = png();
  damaged[20] ^= 1;
  const invalid = [
    damaged, png().subarray(0, -1), Buffer.concat([png(), Buffer.from('extra')]),
    png([], [5, 0, 0, 0]), png([], [0, 0]), png([], [0], 0xffffffff),
    png([chunk('FAKE')]), chunk('IDAT'), Buffer.from('not png'),
  ].map(bytes => bytes.toString('base64'));
  for (const body of [
    '{', null, [], Buffer.from([34, 255, 34]), { type: 'bug', message: 'private' }, { ...bug, message: ' \n' },
    { ...bug, type: 'other' }, { ...bug, email: null }, { ...bug, log: {} },
    { ...bug, images: {} }, { ...bug, path: 'private' }, { ...bug, message: 'x'.repeat(10001) },
    { ...bug, images: Array(5).fill(png().toString('base64')) },
    ...[null, ...invalid, png().toString('base64') + ' '].map(image => ({ ...bug, images: [image] })),
  ]) {
    advance(60000);
    assert.deepEqual(await send(body), [400, '{"ok":false}']);
  }
  assert.deepEqual(readdirSync(directory), []);
});

test('limits use UTF-8 bytes for logs, decoded bytes for images and wire bytes for JSON', async t => {
  const { send } = await receiver(t);
  const log = 'é'.repeat(mib / 2);
  const image = size => png([chunk('tEXt', Buffer.alloc(size - png().length - 12))]).toString('base64');
  assert.equal((await send({ ...bug, log: log + 'x' }))[0], 413);
  assert.equal((await send({ ...bug, images: [image(5 * mib + 1)] }))[0], 413);
  assert.equal((await send({ ...bug, message: '😀'.repeat(10000), log, images: [image(5 * mib)] }))[0], 201);
  const wire = JSON.stringify(bug).padEnd(24 * mib);
  assert.equal((await send(wire))[0], 201);
  assert.equal((await send(wire + ' ', { headers: { 'transfer-encoding': 'chunked' } }))[0], 413);
});

async function statusBeforeBody(port, length) {
  const req = request({
    host: '127.0.0.1', port, method: 'POST', path: '/feedback', agent: false,
    headers: { 'content-type': 'application/json', 'content-length': length },
  });
  req.setTimeout(5000, () => req.destroy(new Error('Receiver waited for the body')));
  try {
    req.flushHeaders();
    const [res] = await once(req, 'response');
    res.resume();
    return res.statusCode;
  } finally {
    req.destroy();
  }
}

test('four individually permitted PNGs can exceed the encoded request limit', async t => {
  const { port, directory } = await receiver(t);
  const image = png([chunk('tEXt', Buffer.alloc(5 * mib - png().length - 12))]).toString('base64');
  const length = Buffer.byteLength(JSON.stringify({ ...bug, images: Array(4).fill(image) }));
  assert.ok(length > 24 * mib);
  assert.equal(await statusBeforeBody(port, length), 413);
  assert.deepEqual(readdirSync(directory), []);
});

test('invalid uploads exhaust the limit before the next body is read', async t => {
  const { send, port, directory } = await receiver(t);
  const invalid = { ...bug, images: ['ZmFrZQ=='] };
  for (let i = 0; i < 5; i++) assert.equal((await send(invalid))[0], 400);
  assert.equal((await send(invalid))[0], 429);
  assert.equal(await statusBeforeBody(port, 100), 429);
  assert.deepEqual(readdirSync(directory), []);
});

test('rolling limit uses the peer address and ignores forwarded headers', async t => {
  const { send, advance } = await receiver(t);
  const requests = Array.from({ length: 6 }, (_, i) => send(bug, { headers: { 'x-forwarded-for': String(i) } }));
  assert.deepEqual((await Promise.all(requests)).map(([status]) => status).sort(), [201, 201, 201, 201, 201, 429]);
  assert.equal((await send(bug, { localAddress: '127.0.0.2' }))[0], 201);
  advance(59999);
  assert.equal((await send(bug))[0], 429);
  advance(1);
  assert.equal((await send(bug))[0], 201);
});

test('retention deletes only expired reports and failed writes cannot acknowledge receipt', async t => {
  const { send, directory, advance } = await receiver(t);
  await send(bug);
  const old = join(directory, readdirSync(directory)[0]);
  const unrelated = join(directory, 'other.json');
  writeFileSync(unrelated, '');
  utimesSync(unrelated, 1, 1);
  advance(29 * 86400000);
  await send(bug);
  assert.equal(readdirSync(directory).length, 3);
  advance(86400000 + 1000);
  await send(bug);
  assert.throws(() => statSync(old), { code: 'ENOENT' });
  assert.equal(readdirSync(directory).length, 3);
  statSync(unrelated);
  rmSync(directory, { recursive: true });
  assert.deepEqual(await send(bug), [500, '{"ok":false}']);
});

test('startup expires reports and pending files at the 30-day boundary before any request', async t => {
  const { directory, now } = await receiver(t, (folder, now) => {
    mkdirSync(folder, { mode: 0o700 });
    const cutoff = now - 30 * 86400000;
    for (const timestamp of [cutoff, cutoff + 1]) {
      for (const suffix of ['json', 'tmp']) {
        writeFileSync(join(folder, `report-${timestamp}-${crypto.randomUUID()}.${suffix}`), String(timestamp));
      }
    }
  });
  const retained = readdirSync(directory);
  assert.equal(retained.length, 2);
  for (const name of retained) assert.equal(readFileSync(join(directory, name), 'utf8'), String(now - 30 * 86400000 + 1));
  assert.deepEqual(retained.map(name => name.split('.').at(-1)).sort(), ['json', 'tmp']);
});

test('exclusive write and rename failures preserve existing files and clean up owned temporary files', async t => {
  const { send, directory, now } = await receiver(t);
  const id = crypto.randomUUID();
  const uuid = t.mock.method(crypto, 'randomUUID', () => id);
  syncBuiltinESMExports();
  try {
    const base = `report-${now}-${id}`;
    const pending = join(directory, base + '.tmp');
    writeFileSync(pending, 'existing');
    assert.deepEqual(await send(bug), [500, '{"ok":false}']);
    assert.equal(readFileSync(pending, 'utf8'), 'existing');
    rmSync(pending);
    mkdirSync(join(directory, base + '.json'));
    assert.deepEqual(await send(bug), [500, '{"ok":false}']);
    assert.deepEqual(readdirSync(directory), [base + '.json']);
  } finally {
    uuid.mock.restore();
    syncBuiltinESMExports();
  }
});
