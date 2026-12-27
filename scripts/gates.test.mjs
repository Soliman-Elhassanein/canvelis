import assert from 'node:assert/strict';
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import { appTests, flutterTestCommand, runSteps } from './gates.mjs';

const read = (file) => readFileSync(new URL(file, import.meta.url), 'utf8');

test('GitHub runs every step of the gates and every app test file exactly once', () => {
  const workflow = read('../.github/workflows/gates.yml');
  const steps = [...read('gates.mjs').matchAll(/\{ name: '([^']+)', cmd:/g)].map((match) => match[1]);
  assert.ok(steps.length > 0);
  for (const step of steps) assert.ok(workflow.includes(`"${step}"`), `${step} is missing from gates.yml`);

  const parts = [...workflow.matchAll(/"flutter test".*part: (\d+\/\d+)/g)].map((match) => match[1]);
  assert.deepEqual(parts, parts.map((_, i) => `${i + 1}/${parts.length}`));
  const files = readdirSync(new URL('../app/test', import.meta.url), { recursive: true })
    .filter((file) => file.endsWith('_test.dart'));
  const targets = parts.flatMap((part) => [...flutterTestCommand(4, part).matchAll(/"test\/(.*?)"/g)].map((m) => m[1]));
  assert.deepEqual(targets.sort(), files.sort());
  assert.deepEqual(appTests('1/1').sort(), files);
});

test('Flutter widget tests use CPU rendering with bounded concurrency on every shard', () => {
  for (const [cpus, limit] of [[1, 1], [4, 2], [24, 6]]) {
    const command = `flutter test --dart-define=CANVELIS_VELLO_GPU=false --concurrency=${limit}`;
    assert.equal(flutterTestCommand(cpus), command);
    const [pdf] = appTests('5/5');
    assert.equal(path.basename(pdf), 'pdf_window_test.dart');
    assert.equal(flutterTestCommand(cpus, '5/5'), `${command} "test/${pdf}"`);
  }
});

test('a failed step survives completion of the other steps', async (t) => {
  const folder = mkdtempSync(path.join(tmpdir(), 'gates-'));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const attempts = path.join(folder, 'attempts');
  const cmd = `node -e 'const fs = require("fs"), file = ${JSON.stringify(attempts)}; fs.appendFileSync(file, "x"); process.exitCode = fs.statSync(file).size === 1 ? 1 : 0'`;
  const rows = await runSteps([
    { name: 'rust core', cmd },
    { name: 'rust lint', cmd: 'exit 0' },
    { name: 'flutter test', cmd: 'exit 0' },
  ]);
  assert.equal(readFileSync(attempts, 'utf8'), 'x');
  assert.deepEqual(rows.map(({ result }) => result), ['FAIL', 'PASS', 'PASS']);
});

test('steps that share a queue never overlap', async () => {
  const folder = mkdtempSync(path.join(tmpdir(), 'gates-'));
  const mark = JSON.stringify(path.join(folder, 'finished'));
  const rows = await runSteps([
    { name: 'first', cmd: `node -e 'setTimeout(() => require("fs").writeFileSync(${mark}, ""), 200)'`, queue: 'gpu' },
    { name: 'second', cmd: `node -e 'require("fs").accessSync(${mark})'`, queue: 'gpu' },
  ]);
  rmSync(folder, { recursive: true });
  assert.deepEqual(rows.map(({ result }) => result), ['PASS', 'PASS']);
});

test('moving tests into feature folders preserves setup and keeps helpers out of shards', async (t) => {
  const root = mkdtempSync(path.join(tmpdir(), 'shards-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const runner = path.join(root, 'scripts/gates.mjs');
  mkdirSync(path.dirname(runner));
  copyFileSync(new URL('gates.mjs', import.meta.url), runner);
  const files = ['audio/sound_test.dart', 'pdf/pdf_window_test.dart', 'tools/new_name_test.dart'];
  for (const file of [...files, 'tools/helper.dart']) {
    const target = path.join(root, 'app/test', file);
    mkdirSync(path.dirname(target), { recursive: true });
    writeFileSync(target, '');
  }
  const gates = await import(pathToFileURL(runner));
  assert.deepEqual(gates.appTests('3/3'), [files[1]]);
  assert.deepEqual(['1/3', '2/3', '3/3'].flatMap(gates.appTests).sort(), files);
  assert.deepEqual(gates.appTests('1/3'), [files[2]]);
  assert.equal(gates.flutterTestCommand(4, '2/3'), `flutter test --dart-define=CANVELIS_VELLO_GPU=false --concurrency=2 "test/${files[0]}"`);
  assert.throws(() => gates.flutterTestCommand(4, '4/5'), /empty/i);
});
