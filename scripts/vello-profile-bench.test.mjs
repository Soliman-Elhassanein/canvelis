import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { completeHandwriting, handwritingCadenceMatches, heavyRows, heavyTable, parseArgs, screenIsUsable, validateHeavyRun, validateMixedHandwriting, validateSoakRun } from './vello-profile-bench.mjs';

function handwriting(seed = 42, single = false) {
  const row = (samples, releases) => ({
    verdict: 'pass', cadence_verdict: 'pass', expected_samples: samples, expected_releases: releases,
    synthetic_contact_us: Math.round(samples * 1000000 / 60), observed_contact_us: Math.round(samples * 1000000 / 60),
    expected_action_frames: samples + releases, frames_total: samples + releases, valid_samples: samples + releases,
  });
  const groups = single ? { normal: row(50, 1) }
    : { normal: row(1350, 27), long: row(240, 1), very_long: row(600, 1), extreme: row(1200, 1) };
  return { ...(single ? row(50, 1) : row(3390, 30)), replay_hz: 60, replay_seed: seed,
    replay_clock: 'synthetic', replay_contacts: single ? 1 : 30, by_duration: groups };
}

test('mixed_check accepts only its own two seeds and reduced extreme zooms', () => {
  for (const suite of ['mixed', 'mixed_check']) {
    const opts = parseArgs(['--out', 'x', '--suite', suite]);
    assert.equal(opts.suite, suite);
    assert.deepEqual(opts.modes, ['vello_direct', 'vello_cpu']);
    const data = { suite, workloads: {} };
    for (const seed of [101, 202]) {
      const scales = {};
      for (const z of [-2, 0, 3]) {
        scales['log10_' + z] = { write: handwriting(seed, suite === 'mixed_check' && z !== 0) };
      }
      data.workloads['mixed_scene_seed_' + seed] = { scales };
    }
    assert.deepEqual(validateMixedHandwriting(data, suite), []);
    const other = suite === 'mixed' ? 'mixed_check' : 'mixed';
    assert.deepEqual(validateMixedHandwriting(data, other), ['mixed_suite_mismatch']);
    assert.ok(validateMixedHandwriting({ ...data, suite: other }, other).length);
    const scales = data.workloads.mixed_scene_seed_202.scales;
    const incomplete = ['incomplete_mixed_scene_seed_202_log10_3_write'];
    scales.log10_3.write.replay_contacts = 2;
    assert.deepEqual(validateMixedHandwriting(data, suite), incomplete);
    scales.log10_3.write = handwriting(202, suite === 'mixed_check');
    scales.log10_3.write.valid_samples--;
    assert.deepEqual(validateMixedHandwriting(data, suite), incomplete);
    scales.log10_3.write.valid_samples++;
    scales.log10_3.write.by_duration.normal.valid_samples--;
    assert.deepEqual(validateMixedHandwriting(data, suite), incomplete);
    scales.log10_3.write = handwriting(202, suite === 'mixed');
    assert.ok(validateMixedHandwriting(data, suite).length);
    scales.log10_3.write = handwriting(202, suite === 'mixed_check');
    scales.log10_0.write = handwriting(202, true);
    assert.ok(validateMixedHandwriting(data, suite).length);
    delete scales.log10_0;
    assert.deepEqual(validateMixedHandwriting(data, suite), ['incomplete_mixed_scene_seed_202_log10_0_write']);
    delete data.workloads.mixed_scene_seed_101;
    assert.ok(validateMixedHandwriting(data, suite).includes('incomplete_mixed_scene_seed_101_log10_0_write'));
  }
});

test('handwriting reports require matched samples and releases in every duration', () => {
  const draw = handwriting();
  const groups = draw.by_duration;
  assert.equal(completeHandwriting(draw, 42), true);
  assert.equal(handwritingCadenceMatches(draw), true);
  assert.equal(completeHandwriting({ ...draw, replay_contacts: undefined }, 42), true);
  groups.long.observed_contact_us = 8000000;
  assert.equal(completeHandwriting(draw, 42), true);
  assert.equal(handwritingCadenceMatches(draw), false);
  assert.equal(completeHandwriting(draw, 101), false);
  assert.equal(completeHandwriting({ ...draw, replay_clock: 'actual' }, 42), false);
  groups.long.observed_contact_us = null;
  assert.equal(completeHandwriting(draw, 42), false);
  groups.long.observed_contact_us = 4000000;
  groups.extreme.valid_samples--;
  assert.equal(completeHandwriting(draw, 42), false);
  groups.extreme.valid_samples++;
  delete groups.long;
  assert.equal(completeHandwriting(draw, 42), false);
});

function validSoakData() {
  return {
    workloads: {
      soak: {
        completed: true,
        workload: 'growing',
        target_minutes: 1,
        elapsed_seconds: 60.1,
        cycles: 120,
        stopped_for_safety: false,
        samples_count: 5,
        memory_summary: {
          samples: 5,
          start_bytes: 380 * 1024 * 1024,
          end_bytes: 390 * 1024 * 1024,
          peak_bytes: 395 * 1024 * 1024,
          delta_bytes: 10 * 1024 * 1024,
        },
        expected_frames: 600,
        matched_frames: 600,
        callback_matched_frames: 600,
        ambiguous_frames: 0,
        unmatched_frames: 0,
        dropped_latencies: 0,
        total_ink_paths: { gpuDirect: 450, cpuReadback: 150 },
      },
    },
  };
}

test('validateSoakRun accepts complete valid soak data', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'soak-valid-'));
  const rawLog = path.join(dir, 'soak.jsonl');
  fs.writeFileSync(rawLog, Array.from({ length: 5 }, (_, i) => JSON.stringify({ i })).join('\n') + '\n');
  try {
    const errors = validateSoakRun(validSoakData(), {
      workspaceSwitched: false,
      timedOut: false,
      verifiedWindow: { pid: 123, workspace: 5 },
      expectedWorkspace: 5,
      expectedWorkload: 'growing',
      expectedMinutes: 1,
      rawLogPath: rawLog,
    });
    assert.deepEqual(errors, []);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('validateSoakRun rejects partial, short, wrong-workload, mismatched, or truncated soak runs', () => {
  const opts = {
    workspaceSwitched: false,
    timedOut: false,
    verifiedWindow: { pid: 123, workspace: 5 },
    expectedWorkspace: 5,
    expectedWorkload: 'growing',
    expectedMinutes: 1,
  };

  assert.ok(validateSoakRun({ workloads: {} }, opts).includes('missing_soak_workload'));

  const incomplete = validSoakData();
  incomplete.workloads.soak.completed = false;
  assert.ok(validateSoakRun(incomplete, opts).includes('soak_not_completed'));

  const nearMiss = validSoakData();
  nearMiss.workloads.soak.elapsed_seconds = 59.9;
  assert.ok(validateSoakRun(nearMiss, opts).includes('soak_short_duration'));

  const shortRun = validSoakData();
  shortRun.workloads.soak.elapsed_seconds = 30.0;
  assert.ok(validateSoakRun(shortRun, opts).includes('soak_short_duration'));

  const wrongWl = validSoakData();
  wrongWl.workloads.soak.workload = 'balanced';
  assert.ok(validateSoakRun(wrongWl, opts).includes('soak_wrong_workload'));

  const badCounts = validSoakData();
  badCounts.workloads.soak.matched_frames = 599;
  badCounts.workloads.soak.unmatched_frames = 1;
  badCounts.workloads.soak.ambiguous_frames = 1;
  badCounts.workloads.soak.dropped_latencies = 2;
  badCounts.workloads.soak.callback_matched_frames = 598;
  badCounts.workloads.soak.total_ink_paths = { gpuDirect: 500, unknown: 1 };
  const errs = validateSoakRun(badCounts, opts);
  assert.ok(errs.includes('soak_unmatched_frames'));
  assert.ok(errs.includes('soak_ambiguous_frames'));
  assert.ok(errs.includes('soak_frame_count_mismatch'));
  assert.ok(errs.includes('soak_dropped_latencies'));
  assert.ok(errs.includes('soak_callback_count_mismatch'));
  assert.ok(errs.includes('soak_ink_path_count_mismatch'));
  assert.ok(errs.includes('soak_unknown_ink_path'));

  const unavailable = validSoakData();
  unavailable.workloads.soak.total_ink_paths = { gpuDirect: 599, unavailable: 1 };
  assert.deepEqual(validateSoakRun(unavailable, opts), ['soak_unknown_ink_path']);

  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'soak-trunc-'));
  const rawLog = path.join(dir, 'soak.jsonl');
  fs.writeFileSync(rawLog, '{"i":0}\n{"i":1}\n');
  try {
    const truncErrs = validateSoakRun(validSoakData(), { ...opts, rawLogPath: rawLog });
    assert.ok(truncErrs.includes('soak_raw_log_row_mismatch'));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

function heavyData(p95, score = {}) {
  const time = { p50_us: 2000, p95_us: p95, p99_us: p95 + 1000, max_us: 90000 };
  return {
    workloads: {
      heavy: {
        completed: true,
        problems: [],
        spaces: {
          endless: {
            all: {
              actions: {
                pan_slow: {
                  frames: 600, frame_time: time, late_frames: 3, memory_peak_bytes: 512 * 1048576, blank_frames: 0, missing_samples: 1,
                  ink_paths: { gpuDirect: 598, mixed: 2 }, recorded_reasons: { tile_version_mismatch: 1 }, worked_out_reasons: { live_stroke: 1 },
                  ...score,
                },
              },
            },
          },
        },
      },
    },
  };
}

test('the heavy suites run the app as released and any suite can be repeated', () => {
  const heavy = parseArgs(['--out', 'x', '--suite', 'heavy', '--repeat', '3', '--device', 'tablet']);
  assert.equal(heavy.timeoutSec, 7200);
  assert.equal(parseArgs(['--out', 'x', '--suite', 'heavy_check']).timeoutSec, 5400);
  assert.equal(parseArgs(['--out', 'x', '--suite', 'heavy', '--timeout-sec', '9000']).timeoutSec, 9000);
  assert.deepEqual([heavy.modes, heavy.repeat, heavy.device], [['native_default'], 3, 'tablet']);
  assert.deepEqual(parseArgs(['--out', 'x']).modes, ['vello_direct', 'vello_cpu']);
  assert.throws(() => parseArgs(['--out', 'x', '--suite', 'mixed', '--device', 'tablet']), /--device/);
  assert.deepEqual([heavy.fullScenes, parseArgs(['--out', 'x', '--suite', 'heavy', '--full-scenes']).fullScenes], [false, true]);
  assert.throws(() => parseArgs(['--out', 'x', '--full-scenes']), /--full-scenes/);
  assert.throws(() => parseArgs(['--out', 'x', '--repeat', '0']), /--repeat/);
});

test('heavyRows takes the middle run, the worst blank count and the spread at the 95th percentile', () => {
  const [row] = heavyRows([heavyData(8000), heavyData(10000, { blank_frames: 4 }), heavyData(9000)]);
  assert.equal(row.p95_us, 9000);
  assert.equal(row.blank_frames, 4);
  assert.equal(row.p95_spread, 0.25);
  assert.equal(row.runs, 3);
  assert.deepEqual(row.ink_paths, { gpuDirect: 1794, mixed: 6 });
  assert.deepEqual(row.reasons, { tile_version_mismatch: 3, live_stroke: 3 });
  assert.equal(heavyRows([heavyData(8000)])[0].p95_spread, null);
});

test('heavyTable shows times, paths and reasons, and marks what was not measured', () => {
  const still = heavyData(null, {
    frames: 0, frame_time: { p50_us: null, p95_us: null, p99_us: null, max_us: null }, memory_peak_bytes: null,
    ink_paths: {}, recorded_reasons: {}, worked_out_reasons: {},
  });
  const [, , moving] = heavyTable(heavyRows([heavyData(8000)])).split('\n');
  assert.match(moving, /\| endless \| all \| pan_slow \| 600 \| 2\.0 \| 8\.0 \| 9\.0 \| 90\.0 \| 3 \| 512 \| 0 \| gpuDirect 99%, mixed 1% \|/);
  assert.match(moving, /tile_version_mismatch 50%, live_stroke 50%/);
  const [, , resting] = heavyTable(heavyRows([still])).split('\n');
  assert.match(resting, /\| 0 \| – \| – \| – \| – \|/);
});

test('heavy reports retain each matched save and mark absent video evidence', () => {
  const data = heavyData(8000);
  const scene = data.workloads.heavy.spaces.endless.all;
  scene.actions.write = scene.actions.pan_slow;
  scene.video = [{ save_gap: { p95_us: 42000 }, control_gap: { p95_us: 40000 } }];
  const rows = heavyRows([data, data]);
  assert.deepEqual(rows[1].video, [...scene.video, ...scene.video]);
  assert.match(heavyTable(rows), /42\.0 \/ 40\.0, 42\.0 \/ 40\.0/);
  assert.doesNotMatch(heavyTable(heavyRows([heavyData(8000)])), /Video/);
  scene.video = [];
  assert.match(heavyTable(heavyRows([data])), /missing/);
});

test('validateHeavyRun reports a run that stopped early and each problem once', () => {
  assert.deepEqual(validateHeavyRun(heavyData(8000)), []);
  assert.deepEqual(validateHeavyRun(null), ['heavy_not_completed']);
  const stopped = heavyData(8000);
  stopped.error = 'Bad state: no frame came\n#0 main';
  stopped.workloads.heavy.completed = false;
  stopped.workloads.heavy.problems = ['endless all: the test video did not play', 'Bad state: no frame came'];
  assert.deepEqual(validateHeavyRun(stopped), [
    'heavy_failed: Bad state: no frame came', 'heavy_not_completed', 'endless all: the test video did not play',
  ]);
});

test('a device with its screen off or locked is not used', () => {
  const awake = 'mWakefulness=Awake', open = 'mDreamingLockscreen=false isKeyguardShowing=false';
  assert.equal(screenIsUsable(awake, open), true);
  assert.equal(screenIsUsable('mWakefulness=Asleep', open), false);
  assert.equal(screenIsUsable(awake, 'mDreamingLockscreen=true'), false);
});
