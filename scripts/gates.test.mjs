import assert from 'node:assert/strict';
import { mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';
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
  assert.deepEqual(parts.flatMap(appTests).sort(), files.sort());
});

test('Flutter widget tests use CPU rendering with bounded concurrency on every shard', () => {
  for (const [cpus, limit] of [[1, 1], [4, 2], [24, 6]]) {
    const command = `flutter test --dart-define=CANVELIS_VELLO_GPU=false --concurrency=${limit}`;
    assert.equal(flutterTestCommand(cpus), command);
    assert.equal(flutterTestCommand(cpus, '5/5'), `${command} "test/pdf_window_test.dart"`);
  }
});

test('a failed step survives completion of the other steps', async () => {
  const rows = await runSteps([
    { name: 'rust core', cmd: 'exit 1' },
    { name: 'rust lint', cmd: 'exit 0' },
    { name: 'flutter test', cmd: 'exit 0' },
  ]);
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
