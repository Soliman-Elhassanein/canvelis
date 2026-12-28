import assert from 'node:assert/strict';
import { readFileSync, realpathSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { appTests, flutterCommand } from './gates.mjs';

const key = file => file.replaceAll('\\', '/');
const measurement = value => Number.isFinite(value) && value >= 0;

export function balance(groups, durationsMs) {
  const files = groups.flat().sort((a, b) => key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0);
  const requested = new Set(files.map(key));
  assert.ok(durationsMs && typeof durationsMs === 'object' && !Array.isArray(durationsMs));
  for (const [file, duration] of Object.entries(durationsMs)) {
    assert.ok(requested.has(file), `Missing suite: ${file}`);
    assert.ok(measurement(duration), `Invalid duration for ${file}`);
  }
  const isolated = groups.length > 1 && files.find(file => path.basename(file) === 'pdf_window_test.dart');
  const pool = files.filter(file => file !== isolated);
  const known = file => Object.hasOwn(durationsMs, key(file));
  const cost = file => durationsMs[key(file)];
  const measured = pool.filter(known).sort((a, b) => cost(b) - cost(a));
  if (!measured.length || groups.length === 1) return groups;

  const shards = Array.from({ length: groups.length - Number(Boolean(isolated)) }, () => ({ files: [], load: 0 }));
  for (const file of [...measured, ...pool.filter(file => !known(file))]) {
    const compare = (a, b) => {
      const load = a.load - b.load;
      const count = a.files.length - b.files.length;
      return known(file) ? load || count : count || load;
    };
    const shard = shards.reduce((best, next) => compare(next, best) < 0 ? next : best);
    shard.files.push(file);
    if (known(file)) shard.load += cost(file);
  }
  const result = shards.map(shard => shard.files);
  if (isolated) result.push([isolated]);
  return result;
}

export function plans({ cpus, durationsMs }) {
  assert.ok(Number.isSafeInteger(cpus) && cpus > 0);
  const baseline = Array.from({ length: 5 }, (_, i) => appTests(`${i + 1}/5`));
  const requested = appTests('1/1').sort();
  const plan = groups => {
    assert.deepEqual(groups.flat().sort(), requested);
    return groups.map(files => ({ files, command: flutterCommand(files, cpus) }));
  };
  return { before: plan(baseline), after: plan(balance(baseline, durationsMs)) };
}

function variance(values) {
  const mean = values.reduce((sum, value) => sum + value, 0) / values.length;
  return values.reduce((sum, value) => sum + (value - mean) ** 2, 0) / values.length;
}

function summarize(rows, plan) {
  assert.equal(rows.length, plan.length);
  for (const [i, row] of rows.entries()) {
    assert.equal(row.command, plan[i].command);
    assert.equal(row.result, 'PASS');
    assert.ok(measurement(row.wallMs) && measurement(row.cpuMs));
    assert.ok(Number.isSafeInteger(row.skipped) && row.skipped >= 0);
  }
  const sum = select => rows.reduce((total, row) => total + select(row), 0);
  return {
    maxWallMs: Math.max(...rows.map(row => row.wallMs)),
    totalCpuMs: sum(row => row.cpuMs),
    wallVarianceMs2: variance(rows.map(row => row.wallMs)),
    skipped: sum(row => row.skipped),
  };
}

export function compare(input, pairs) {
  const plan = plans(input);
  assert.ok(pairs.length > 0);
  const runs = pairs.map(pair => {
    const before = summarize(pair.before, plan.before);
    const after = summarize(pair.after, plan.after);
    assert.equal(after.skipped, before.skipped, 'Skip count changed');
    return { before, after };
  });
  const spread = side => runs.length < 2 ? null : {
    maxWallVarianceMs2: variance(runs.map(run => run[side].maxWallMs)),
    totalCpuVarianceMs2: variance(runs.map(run => run[side].totalCpuMs)),
  };
  return { runs, before: spread('before'), after: spread('after') };
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [input, ...pairs] = process.argv.slice(2).map(file => JSON.parse(readFileSync(file, 'utf8')));
  console.log(JSON.stringify(pairs.length ? compare(input, pairs) : plans(input), null, 2));
}
