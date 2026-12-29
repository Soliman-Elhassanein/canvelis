import { createHash, randomUUID } from 'node:crypto';
import { lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isDeepStrictEqual } from 'node:util';
import { sanitizePng } from './feedback-png.mjs';

const mib = 1024 ** 2;
const requestLimit = 24 * mib;
const fields = new Set(['type', 'message', 'email', 'images', 'log']);

function validate(report) {
  if (!report || !['bug', 'feature'].includes(report.type) ||
      Object.keys(report).some(key => !fields.has(key)) ||
      typeof report.message !== 'string' || !report.message.trim() ||
      report.message.length > 20000 || [...report.message].length > 10000 ||
      ('email' in report && typeof report.email !== 'string') ||
      ('log' in report && typeof report.log !== 'string') ||
      !Array.isArray(report.images) || report.images.length > 4 ||
      report.images.some(image => typeof image !== 'string')) return 400;
  if (Buffer.byteLength(report.log ?? '') > mib ||
      report.images.some(image => Buffer.byteLength(image, 'base64') > 5 * mib)) return 413;
  report.images = report.images.map(sanitizePng);
  return 201;
}

function expire(directory, now, keyDigest) {
  const info = lstatSync(directory);
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o077)) {
    throw new Error('Feedback storage requires a private directory');
  }
  const cutoff = now - 30 * 86400000;
  let existing;
  for (const name of readdirSync(directory)) {
    const match = /^report-(\d+)-([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|[0-9a-f]{64})\.(json|tmp)$/.exec(name);
    if (!match) continue;
    if (Number(match[1]) <= cutoff) rmSync(join(directory, name), { force: true });
    else if (match[2] === keyDigest && match[3] === 'json') existing = join(directory, name);
  }
  return existing;
}

function store(directory, now, report, key) {
  const digest = key && createHash('sha256').update(key).digest('hex');
  const existing = expire(directory, now, digest);
  if (existing) {
    if (!lstatSync(existing).isFile()) return 500;
    return isDeepStrictEqual(JSON.parse(readFileSync(existing, 'utf8')), report) ? 201 : 409;
  }
  const base = join(directory, `report-${now}-${digest ?? randomUUID()}`);
  const pending = base + '.tmp';
  try {
    writeFileSync(pending, JSON.stringify(report, null, 2), { flag: 'wx', mode: 0o600 });
    renameSync(pending, base + '.json');
    return 201;
  } catch (error) {
    if (error.code !== 'EEXIST') rmSync(pending, { force: true });
    throw error;
  }
}

export function listenForFeedback(directory, port, clock = Date.now) {
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  expire(directory, clock());
  const clients = new Map();
  const server = createServer(async (req, res) => {
    function reply(status) {
      res.writeHead(status, { 'Content-Type': 'application/json', Connection: 'close' });
      res.end(JSON.stringify({ ok: status === 201 }));
    }
    if (req.url !== '/feedback') return reply(404);
    if (req.method !== 'POST') return reply(405);
    const client = req.socket.remoteAddress;
    const now = clock();
    const recent = (clients.get(client) ?? []).filter(time => time > now - 60000);
    if (recent.length >= 5) return reply(429);
    clients.set(client, [...recent, now]);
    const key = req.headers['idempotency-key'];
    if (key !== undefined && !/^[0-9a-f]{32}$/.test(key)) return reply(400);
    if (!/^application\/json(?:\s*;|$)/i.test(req.headers['content-type'])) return reply(415);
    if (Number(req.headers['content-length']) > requestLimit) return reply(413);
    const chunks = [];
    let size = 0;
    try {
      for await (const chunk of req.iterator({ destroyOnReturn: false })) {
        size += chunk.length;
        if (size > requestLimit) return reply(413);
        chunks.push(chunk);
      }
    } catch {
      return reply(400);
    }
    let report;
    try {
      report = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(Buffer.concat(chunks)));
      const status = validate(report);
      if (status !== 201) return reply(status);
    } catch {
      return reply(400);
    }
    try {
      return reply(store(directory, clock(), report, key));
    } catch {
      return reply(500);
    }
  });
  const cleanup = setInterval(() => {
    const now = clock();
    for (const [client, times] of clients) {
      if (times.at(-1) <= now - 60000) clients.delete(client);
    }
    try {
      expire(directory, now);
    } catch {
      console.error('Feedback cleanup failed');
    }
  }, 60000);
  cleanup.unref();
  server.once('close', () => clearInterval(cleanup));
  return server.listen(port, '127.0.0.1');
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  listenForFeedback(join(homedir(), '.canvelis-feedback'), 8787);
}
