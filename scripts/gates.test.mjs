import assert from 'node:assert/strict';
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { pathToFileURL } from 'node:url';
import { appTests, flutterTests, runSteps } from './gates.mjs';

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
  const targets = parts.flatMap((part) => [...flutterTests(part, 4).matchAll(/"test\/(.*?)"/g)].map((m) => m[1]));
  assert.deepEqual(targets.sort(), files.sort());
  assert.deepEqual(appTests('1/1').sort(), files);
});

test('Flutter widget tests use CPU rendering with bounded concurrency on every shard', () => {
  for (const [cpus, limit] of [[1, 1], [4, 2], [24, 6]]) {
    const command = `flutter test --dart-define=CANVELIS_VELLO_GPU=false --concurrency=${limit}`;
    assert.ok(flutterTests(undefined, cpus).endsWith(`&& cd app && ${command} --dart-define=RECORDER_TEST=true`));
    const [pdf] = appTests('5/5');
    assert.equal(path.basename(pdf), 'pdf_window_test.dart');
    assert.ok(flutterTests('5/5', cpus).endsWith(`&& cd app && ${command} "test/${pdf}"`));
    for (const part of ['1/5', '2/5', '3/5', '4/5', '5/5']) {
      assert.ok(flutterTests(part, cpus).includes(command), `${part} missing ${command}`);
    }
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

test('only shards with recorder tests build and select silent audio', () => {
  const commands = [undefined, '1/1', '1/5', '2/5', '3/5', '4/5', '5/5'];
  for (const part of commands) {
    const recorder = !part || appTests(part).some((file) => /^recorder(_minimize)?_test\.dart$/.test(path.basename(file)));
    const cmd = flutterTests(part);
    assert.equal(cmd.includes('--features silent-audio'), recorder);
    assert.equal(cmd.includes('--target-dir app/rust/target/recorder'), recorder);
    assert.equal(cmd.includes('--dart-define=RECORDER_TEST=true'), recorder);
  }
});


test('moving tests into feature folders preserves setup and keeps helpers out of shards', async (t) => {
  const root = mkdtempSync(path.join(tmpdir(), 'shards-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const runner = path.join(root, 'scripts/gates.mjs');
  mkdirSync(path.dirname(runner));
  copyFileSync(new URL('gates.mjs', import.meta.url), runner);
  const files = ['audio/recorder_test.dart', 'pdf/pdf_window_test.dart', 'tools/new_name_test.dart'];
  for (const file of [...files, 'tools/helper.dart']) {
    const target = path.join(root, 'app/test', file);
    mkdirSync(path.dirname(target), { recursive: true });
    writeFileSync(target, '');
  }
  const gates = await import(pathToFileURL(runner));
  assert.deepEqual(gates.appTests('3/3'), [files[1]]);
  assert.deepEqual(['1/3', '2/3', '3/3'].flatMap(gates.appTests).sort(), files);
  assert.deepEqual(gates.appTests('1/3'), [files[2]]);
  assert.match(gates.flutterTests('2/3', 4), /--features silent-audio.*--dart-define=CANVELIS_VELLO_GPU=false --concurrency=2 --dart-define=RECORDER_TEST=true "test\/audio\/recorder_test\.dart"$/);
  assert.doesNotMatch(gates.flutterTests('1/3', 4), /silent-audio|RECORDER_TEST/);
  assert.match(gates.flutterTests('1/3', 4), /--dart-define=CANVELIS_VELLO_GPU=false --concurrency=2 "test\/tools\/new_name_test\.dart"$/);
  assert.throws(() => gates.flutterTests('4/5', 4), /empty/i);
  writeFileSync(path.join(root, 'app/test/audio/recorder_minimize_test.dart'), '');
  assert.deepEqual(gates.appTests('2/4'), ['audio/recorder_minimize_test.dart']);
  assert.match(gates.flutterTests('2/4', 4), /--features silent-audio.*--dart-define=RECORDER_TEST=true "test\/audio\/recorder_minimize_test\.dart"$/);
});
