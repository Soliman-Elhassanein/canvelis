import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';
import { appTests, flutterTests, runSteps } from './gates.mjs';
import { balance, plans, compare } from './shard-comparison.mjs';

const pdf = 'pdf/pdf_window_test.dart';
const baseline = [['a', 'b', 'e'], ['c', 'd'], [pdf]];

test('longest first keeps PDF isolated and breaks equal loads and costs consistently', () => {
  const weights = { b: 4, a: 5, d: 2, c: 2 };
  const expected = [['a', 'd'], ['b', 'c', 'e'], [pdf]];
  assert.deepEqual(balance(baseline, weights), expected);
  assert.deepEqual(balance(baseline, { c: 2, d: 2, a: 5, b: 4 }), expected);
  assert.deepEqual(balance(baseline, {}), baseline);
  assert.deepEqual(balance(baseline, { [pdf]: 1 }), baseline);
});

test('missing PDF releases the final shard and unknown files cannot empty a shard', () => {
  const groups = [['a'], ['b'], ['c']];
  assert.deepEqual(balance(groups, { c: 1 }), [['c'], ['a'], ['b']]);
  assert.deepEqual(balance([['a', pdf]], { a: 1 }), [['a', pdf]]);
  assert.throws(() => balance(groups, { missing: 1 }), /missing/);
  for (const cost of [-1, null, Infinity, '1']) {
    assert.throws(() => balance(groups, { a: cost }), /duration/);
  }
});

const files = appTests('1/1');
const recorder = files.find(file => path.basename(file) === 'recorder_test.dart');
const input = { cpus: 4, durationsMs: { [recorder.replaceAll('\\', '/')]: 1 } };

test('both plans cover every real suite once and build the recorder backend exactly where required', () => {
  const { before, after } = plans(input);
  assert.deepEqual(before.map(row => row.command), before.map((_, i) => flutterTests(`${i + 1}/5`, 4)));
  for (const plan of [before, after]) {
    assert.deepEqual(plan.flatMap(row => row.files).sort(), [...files].sort());
    assert.deepEqual(plan.at(-1).files, appTests('5/5'));
    for (const { command, files } of plan) {
      assert.deepEqual([...command.matchAll(/"test\/(.*?)"/g)].map(match => match[1]), files);
      for (const flag of ['--features silent-audio', '--target-dir app/rust/target/recorder', '--dart-define=RECORDER_TEST=true']) {
        assert.equal(command.includes(flag), files.includes(recorder) || files.some(file => path.basename(file) === 'recorder_minimize_test.dart'));
      }
    }
  }
});

function pair() {
  const rows = plan => plan.map(({ command }, i) => ({
    command, wallMs: i + 1, cpuMs: 2, skipped: i, result: 'PASS',
  }));
  const { before, after } = plans(input);
  return { before: rows(before), after: rows(after) };
}

test('paired results separate observed shard wall variance from CPU and allow skips to move', () => {
  const run = pair();
  run.after[0].skipped++;
  run.after[1].skipped--;
  run.after[4].wallMs = 4;
  const report = compare(input, [run, pair()]);
  const [result] = report.runs;
  assert.equal(report.before.maxWallVarianceMs2, 0);
  assert.equal(report.after.maxWallVarianceMs2, 0.25);
  assert.equal(report.after.totalCpuVarianceMs2, 0);
  assert.equal(compare(input, [run]).before, null);
  assert.deepEqual(result.before, { maxWallMs: 5, totalCpuMs: 10, wallVarianceMs2: 2, skipped: 10 });
  assert.equal(result.after.maxWallMs, 4);
});

test('reject incomplete measurements, repeated shards, changed skips and failed steps', () => {
  for (const mutate of [
    rows => rows.pop(),
    rows => rows[0] = rows[1],
    rows => rows[0].cpuMs = null,
    rows => rows[0].skipped++,
    rows => rows[0].result = 'FAIL',
  ]) {
    const run = pair();
    mutate(run.after);
    assert.throws(() => compare(input, [run]));
  }
});

test('a failed Flutter shard stays failed when its queue continues', async () => {
  const rows = await runSteps([
    { name: 'app 1', cmd: 'exit 1', queue: 'gpu' },
    { name: 'app 2', cmd: 'exit 0', queue: 'gpu' },
  ]);
  assert.deepEqual(rows.map(row => row.result), ['FAIL', 'PASS']);
});
