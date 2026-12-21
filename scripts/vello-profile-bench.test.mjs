import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { MODES, validateSoakRun } from './vello-profile-bench.mjs';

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
        total_ink_paths: { gpuDirect: 450, cachedFallback: 150 },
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

test('benchmark MODES contain only Vello modes and no legacy CANVELIS_VELLO rollback flag', () => {
  assert.equal('default' in MODES, false);
  for (const [name, mode] of Object.entries(MODES)) {
    for (const def of mode.defines) {
      assert.equal(
        /^CANVELIS_VELLO=/.test(def),
        false,
        `mode ${name} must not pass obsolete CANVELIS_VELLO define: ${def}`,
      );
    }
  }
});
