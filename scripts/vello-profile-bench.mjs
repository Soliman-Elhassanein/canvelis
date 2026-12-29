#!/usr/bin/env node
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const appDir = path.join(repoRoot, 'app');

const HEAVY_SUITES = new Set(['heavy', 'heavy_check']);
const SUPPORTED_SUITES = new Set(['full', 'soak', 'mixed', 'mixed_check', 'perf_focus', ...HEAVY_SUITES]);
const BENCH_TEST = 'integration_test/vello_profile_benchmark_test.dart';
const ANDROID_APP = 'com.canvelis.canvelis';

const NO_PATH = new Set(['unknown', 'unavailable']);

export function completeHandwriting(draw, seed, single = false) {
  const complete = (row, expected) => ['pass', 'fail'].includes(row?.verdict) &&
    row.expected_action_frames === expected && row.frames_total === expected && row.valid_samples === expected;
  if (draw?.replay_hz !== 60 || draw.replay_clock !== 'synthetic' || draw.replay_seed !== seed) return false;
  if (draw.replay_contacts !== undefined && draw.replay_contacts !== (single ? 1 : 30)) return false;
  const groups = draw.by_duration;
  const normal = groups?.normal?.expected_samples;
  const normals = single ? 1 : 27;
  if (!Number.isInteger(normal) || normal < normals * 40 || normal > normals * 119) return false;
  const schedule = single ? { normal } : { normal, long: 240, very_long: 600, extreme: 1200 };
  if (Object.keys(groups).length !== Object.keys(schedule).length) return false;
  let total = 0;
  for (const [name, samples] of Object.entries(schedule)) {
    const releases = name === 'normal' ? normals : 1;
    const row = groups[name];
    if (!complete(row, samples + releases) || row.expected_samples !== samples ||
        !Number.isSafeInteger(row.observed_contact_us) || row.observed_contact_us <= 0 ||
        Math.abs(row.synthetic_contact_us - samples * 1000000 / 60) > releases / 2 ||
        !Number.isSafeInteger(row.synthetic_contact_us) || row.expected_releases !== releases || (row.verdict === 'fail' && draw.verdict === 'pass')) return false;
    total += samples + releases;
  }
  return complete(draw, total);
}

export function handwritingCadenceMatches(draw, single = false) {
  const labels = single ? ['normal'] : ['normal', 'long', 'very_long', 'extreme'];
  return draw?.cadence_verdict === 'pass' && labels.every((name) => {
    const row = draw.by_duration?.[name];
    return row?.cadence_verdict === 'pass' &&
      Math.abs(row.expected_samples * 1000000 / row.observed_contact_us - 60) <= 3;
  });
}

export function validateMixedHandwriting(data, suite) {
  if (data?.suite !== suite || !['mixed', 'mixed_check'].includes(suite)) return ['mixed_suite_mismatch'];
  const errors = [];
  for (const seed of [101, 202]) {
    const key = `mixed_scene_seed_${seed}`;
    for (const zoom of [-2, 0, 3]) {
      const scale = `log10_${zoom}`;
      const draw = data?.workloads?.[key]?.scales?.[scale]?.write;
      const single = suite === 'mixed_check' && zoom !== 0;
      if (!completeHandwriting(draw, seed, single)) errors.push(`incomplete_${key}_${scale}_write`);
      else if (!handwritingCadenceMatches(draw, single)) errors.push(`cadence_mismatch_${key}_${scale}_write`);
    }
  }
  return errors;
}

export const MODES = {
  vello_direct: {
    label: 'Vello GPU direct',
    defines: [
      'CANVELIS_VELLO_DIRECT=force',
      'CANVELIS_VELLO_GPU=true',
    ],
  },
  vello_gpu_readback: {
    label: 'Vello GPU readback',
    defines: [
      'CANVELIS_VELLO_DIRECT=off',
      'CANVELIS_VELLO_GPU=true',
    ],
  },
  vello_cpu: {
    label: 'Vello CPU',
    defines: [
      'CANVELIS_VELLO_DIRECT=off',
      'CANVELIS_VELLO_GPU=false',
    ],
  },
  native_default: {
    label: 'Native default (no defines)',
    defines: [],
  },
};

function parseTargetSpec(spec) {
  const idx = spec.indexOf(':');
  if (idx <= 0) {
    return { name: spec, env: {} };
  }
  const name = spec.slice(0, idx);
  const env = {};
  const rest = spec.slice(idx + 1);
  if (rest.length > 0) {
    for (const pair of rest.split(',')) {
      const eq = pair.indexOf('=');
      if (eq <= 0) throw new Error(`Invalid --gpu-target env pair: ${pair}`);
      env[pair.slice(0, eq)] = pair.slice(eq + 1);
    }
  }
  return { name, env };
}

export function parseArgs(argv) {
  const opts = {
    out: null,
    flutter: process.env.FLUTTER_BIN || 'flutter',
    targets: [],
    modes: null,
    suite: 'full',
    soakMinutes: 30,
    soakWorkload: process.env.CANVELIS_SOAK_WORKLOAD || 'growing',
    workspace: 5,
    width: 1600,
    height: 900,
    extraDefines: [],
    skipBuild: false,
    timeoutSec: null,
    repeat: 1,
    device: null,
    fullScenes: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--out') opts.out = argv[++i];
    else if (a === '--flutter') opts.flutter = argv[++i];
    else if (a === '--gpu-target') opts.targets.push(parseTargetSpec(argv[++i]));
    else if (a === '--modes') opts.modes = argv[++i].split(',');
    else if (a === '--suite') opts.suite = argv[++i];
    else if (a === '--soak-minutes') opts.soakMinutes = Number(argv[++i]);
    else if (a === '--soak-workload') opts.soakWorkload = argv[++i];
    else if (a === '--workspace') opts.workspace = Number(argv[++i]);
    else if (a === '--width') opts.width = Number(argv[++i]);
    else if (a === '--height') opts.height = Number(argv[++i]);
    else if (a === '--dart-define') opts.extraDefines.push(argv[++i]);
    else if (a === '--skip-build') opts.skipBuild = true;
    else if (a === '--timeout-sec') opts.timeoutSec = Number(argv[++i]);
    else if (a === '--repeat') opts.repeat = Number(argv[++i]);
    else if (a === '--device') opts.device = argv[++i];
    else if (a === '--full-scenes') opts.fullScenes = true;
  }
  if (!opts.out) {
    throw new Error('--out <scratch-dir> is required (keep raw logs outside the public repo)');
  }
  if (!SUPPORTED_SUITES.has(opts.suite)) {
    throw new Error(`Unsupported --suite ${opts.suite}; expected one of: ${[...SUPPORTED_SUITES].join(', ')}`);
  }
  const heavy = HEAVY_SUITES.has(opts.suite);
  opts.modes ??= heavy ? ['native_default'] : ['vello_direct', 'vello_cpu'];
  opts.timeoutSec ??= opts.suite === 'heavy' ? 7200 : heavy ? 5400 : 1800;
  if (!Number.isInteger(opts.repeat) || opts.repeat < 1) throw new Error('--repeat needs a whole number of runs');
  if (opts.device && !heavy) throw new Error(`--device runs only these suites: ${[...HEAVY_SUITES].join(', ')}`);
  if (opts.fullScenes && !heavy) throw new Error(`--full-scenes runs only these suites: ${[...HEAVY_SUITES].join(', ')}`);
  if (opts.targets.length === 0) {
    opts.targets.push({ name: 'default_gpu', env: {} });
  }
  if (opts.suite === 'soak' && opts.timeoutSec < opts.soakMinutes * 60 + 300) {
    opts.timeoutSec = opts.soakMinutes * 60 + 300;
  }
  return opts;
}

function hyprJson(cmd) {
  const out = execFileSync('hyprctl', [cmd, '-j'], { encoding: 'utf8' });
  return JSON.parse(out);
}

function sleepMs(ms) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

function isPidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function buildMode(modeName, bundleDir, opts) {
  const mode = MODES[modeName];
  if (!mode) throw new Error(`Unknown mode: ${modeName}`);
  const defines = [...mode.defines, ...opts.extraDefines];
  const args = [
    'build',
    'linux',
    '--profile',
    '-t',
    BENCH_TEST,
    ...defines.flatMap((d) => ['--dart-define', d]),
  ];
  console.log(`\n[build] ${modeName}: ${opts.flutter} ${args.join(' ')}`);
  const env = { ...process.env };
  const extraPath = [];
  const flutterDir = path.dirname(opts.flutter);
  if (flutterDir !== '.') extraPath.push(flutterDir);
  if (spawnSync('which', ['clang++']).status !== 0) {
    const binDir = path.join(opts.out, 'bin');
    fs.mkdirSync(binDir, { recursive: true });
    fs.writeFileSync(path.join(binDir, 'clang'), '#!/bin/sh\nexec /usr/bin/gcc "$@"\n', { mode: 0o755 });
    fs.writeFileSync(path.join(binDir, 'clang++'), '#!/bin/sh\nexec /usr/bin/g++ "$@"\n', { mode: 0o755 });
    extraPath.push(binDir);
  }
  if (extraPath.length > 0) env.PATH = `${extraPath.join(':')}:${env.PATH ?? ''}`;
  const res = spawnSync(opts.flutter, args, { cwd: appDir, env, stdio: 'inherit' });
  if (res.status !== 0) {
    throw new Error(`flutter build linux --profile failed for ${modeName} (exit ${res.status})`);
  }
  const srcBundle = path.join(appDir, 'build', 'linux', 'x64', 'profile', 'bundle');
  fs.rmSync(bundleDir, { recursive: true, force: true });
  fs.mkdirSync(path.dirname(bundleDir), { recursive: true });
  fs.cpSync(srcBundle, bundleDir, { recursive: true });
  console.log(`[build] copied bundle to ${bundleDir}`);
}

function runOnHyprland({ modeName, target, bundleDir, opts, run }) {
  const binary = path.join(bundleDir, 'canvelis');
  const tag = [target.name, modeName, opts.suite, ...(opts.repeat > 1 ? [`run${run}`] : [])].join('_');
  const heavy = HEAVY_SUITES.has(opts.suite);
  const jsonOut = path.join(opts.out, `${tag}.json`);
  const rawLog = path.join(opts.out, `${tag}.jsonl`);
  const stdoutLog = path.join(opts.out, `${tag}.stdout.log`);
  const pidFile = path.join(opts.out, `${tag}.pid`);
  const runnerSh = path.join(opts.out, `${tag}.run.sh`);

  fs.rmSync(jsonOut, { force: true });
  fs.rmSync(pidFile, { force: true });

  const home = path.join(opts.out, 'home', tag);
  if (heavy) fs.rmSync(home, { recursive: true, force: true });
  const envLines = [
    ...(heavy ? ['DATA', 'CONFIG', 'CACHE'].map((kind) => {
      const dir = path.join(home, kind.toLowerCase());
      fs.mkdirSync(dir, { recursive: true });
      return `export XDG_${kind}_HOME=${JSON.stringify(dir)}`;
    }) : []),
    ...Object.entries(target.env).map(([k, v]) => `export ${k}=${JSON.stringify(v)}`),
    `export CANVELIS_BENCH_SUITE=${JSON.stringify(opts.suite)}`,
    `export CANVELIS_BENCH_OUT=${JSON.stringify(jsonOut)}`,
    `export CANVELIS_BENCH_LOG=${JSON.stringify(rawLog)}`,
    `export CANVELIS_BENCH_EXIT="1"`,
    `export CANVELIS_HEAVY_FULL_SCENES="${opts.fullScenes}"`,
    `export CANVELIS_SOAK_MINUTES=${JSON.stringify(String(opts.soakMinutes))}`,
    `export CANVELIS_SOAK_WORKLOAD=${JSON.stringify(String(opts.soakWorkload))}`,
  ];
  const script = [
    '#!/usr/bin/env bash',
    'set -euo pipefail',
    ...envLines,
    `echo $$ > ${JSON.stringify(pidFile)}`,
    `exec ${JSON.stringify(binary)} > ${JSON.stringify(stdoutLog)} 2>&1`,
  ].join('\n') + '\n';
  fs.writeFileSync(runnerSh, script, { mode: 0o755 });

  const wsBefore = hyprJson('activeworkspace').id;
  console.log(`\n[run] ${tag} (active workspace before=${wsBefore}, launching silently on workspace ${opts.workspace})`);
  const luaCmd = `hl.exec_cmd(${JSON.stringify(runnerSh)}, { workspace = "${opts.workspace} silent", float = true, size = { ${opts.width}, ${opts.height} } })`;
  execFileSync('hyprctl', ['eval', luaCmd]);

  let pid = null;
  for (let i = 0; i < 100 && pid === null; i++) {
    if (fs.existsSync(pidFile)) {
      const txt = fs.readFileSync(pidFile, 'utf8').trim();
      if (/^\d+$/.test(txt)) pid = Number(txt);
    }
    if (pid === null) sleepMs(50);
  }
  if (pid === null) {
    throw new Error(`Failed to capture PID for ${tag}`);
  }

  let verifiedWindow = null;
  let workspaceSwitched = false;
  let timedOut = false;
  const started = Date.now();
  try {
    while (isPidAlive(pid)) {
      const wsNow = hyprJson('activeworkspace').id;
      if (wsNow !== wsBefore) workspaceSwitched = true;
      if (!verifiedWindow) {
        const clients = hyprJson('clients');
        const match = clients.find((c) => c.pid === pid);
        if (match) {
          verifiedWindow = {
            pid,
            workspace: match.workspace?.id,
            floating: match.floating,
            size: match.size,
            class: match.class,
          };
          console.log(
            `[run] ${tag} verified window: pid=${pid} ws=${verifiedWindow.workspace} ` +
              `float=${verifiedWindow.floating} size=${JSON.stringify(verifiedWindow.size)} ` +
              `active_ws=${wsNow}`,
          );
        }
      }
      if ((Date.now() - started) / 1000 > opts.timeoutSec) {
        timedOut = true;
        console.error(`[run] ${tag} timed out after ${opts.timeoutSec}s, terminating pid=${pid}`);
        try { process.kill(pid, 'SIGTERM'); } catch {}
        sleepMs(1000);
        if (isPidAlive(pid)) {
          try { process.kill(pid, 'SIGKILL'); } catch {}
        }
        break;
      }
      sleepMs(250);
    }
  } finally {
    if (isPidAlive(pid)) {
      try { process.kill(pid, 'SIGTERM'); } catch {}
      sleepMs(500);
      if (isPidAlive(pid)) {
        try { process.kill(pid, 'SIGKILL'); } catch {}
      }
    }
  }

  const wsAfter = hyprJson('activeworkspace').id;
  if (wsAfter !== wsBefore) workspaceSwitched = true;
  const elapsedSec = ((Date.now() - started) / 1000).toFixed(1);
  console.log(`[run] ${tag} finished in ${elapsedSec}s (ws_before=${wsBefore} ws_after=${wsAfter} switched=${workspaceSwitched} timed_out=${timedOut})`);

  const runErrors = [];
  if (timedOut) runErrors.push('timed_out');
  if (workspaceSwitched && !heavy) runErrors.push('workspace_switched');
  if (!verifiedWindow) runErrors.push('missing_pid_window_placement');
  else if (verifiedWindow.workspace !== opts.workspace) runErrors.push(`wrong_workspace_${verifiedWindow.workspace}`);
  if (!fs.existsSync(jsonOut)) runErrors.push('missing_output_json');

  let data = null;
  if (fs.existsSync(jsonOut)) {
    data = JSON.parse(fs.readFileSync(jsonOut, 'utf8'));
    if (modeName === 'vello_direct' || modeName === 'native_default') {
      const adapter = data.hardware?.adapter;
      if (!adapter || String(adapter).trim() === '') runErrors.push('missing_adapter');
      if (data.hardware?.software_adapter) runErrors.push('software_adapter');
    }
    const workloads = data.workloads ?? {};
    if (heavy) {
      runErrors.push(...validateHeavyRun(data));
    } else if (opts.suite === 'mixed' || opts.suite === 'mixed_check') {
      runErrors.push(...validateMixedHandwriting(data, opts.suite));
      for (const seed of [101, 202]) {
        const seedKey = `mixed_scene_seed_${seed}`;
        const w = workloads[seedKey];
        if (!w || !w.scales || !w.revisit) {
          runErrors.push(`missing_${seedKey}`);
        } else if ((w.revisit.missing_samples ?? 0) > 0) {
          runErrors.push(`ineligible_${seedKey}_revisit`);
        }
      }
      const rc = workloads.release_latency_control;
      const requiredControls = [
        'onlyPumps_noop_empty',
        'onlyPumps_noop_100k',
        'onlyPumps_drag_continue_100k',
        'onlyPumps_release_100k',
        'onlyPumps_clone_100k',
        'fullyLive_noop_empty',
        'fullyLive_noop_100k',
        'fullyLive_drag_continue_100k',
        'fullyLive_release_100k',
        'fullyLive_clone_100k',
        'fullyLive_whole_clone_100k',
        'continuous_fullyLive_release_100k',
      ];
      if (!rc) {
        runErrors.push('missing_release_latency_control');
      } else {
        for (const key of requiredControls) {
          const entry = rc[key];
          if (!entry) {
            runErrors.push(`missing_control_${key}`);
          } else if ((entry.ineligible_cycles ?? 0) > 0 || (entry.e2e?.count ?? 0) === 0) {
            runErrors.push(`ineligible_control_${key}`);
          }
        }
        const cont = rc.continuous_fullyLive_release_100k;
        if (cont) {
          const cycles = Array.isArray(cont.per_cycle) ? cont.per_cycle : [];
          if (cycles.length !== 20) {
            runErrors.push(`continuous_cycle_count_${cycles.length}`);
          }
          for (const cyc of cycles) {
            if (!cyc?.eligible || cyc.up_input_id == null || cyc.frame_id == null) {
              runErrors.push(`continuous_unlinked_cycle_${cyc?.cycle}`);
              break;
            }
            if (!cyc.actual_ink_path || NO_PATH.has(cyc.actual_ink_path)) {
              runErrors.push(`continuous_missing_ink_path_cycle_${cyc?.cycle}`);
              break;
            }
          }
        }
      }
    } else if (opts.suite === 'full') {
      if (!completeHandwriting(workloads.pen_10k?.draw, 42)) runErrors.push('incomplete_pen_10k_draw');
      else if (!handwritingCadenceMatches(workloads.pen_10k.draw)) runErrors.push('cadence_mismatch_pen_10k_draw');
      const rep = workloads.selection_duplicate_drop_repeats_100k;
      if (!rep) {
        runErrors.push('missing_selection_duplicate_drop_repeats_100k');
      } else if ((rep.clone_ineligible_cycles ?? 0) > 0 || (rep.drop_ineligible_cycles ?? 0) > 0) {
        runErrors.push('ineligible_selection_duplicate_drop_repeats_100k');
      }
    } else if (opts.suite === 'soak') {
      for (const err of validateSoakRun(data, {
        workspaceSwitched,
        timedOut,
        verifiedWindow,
        expectedWorkspace: opts.workspace,
        expectedWorkload: opts.soakWorkload,
        expectedMinutes: opts.soakMinutes,
        rawLogPath: rawLog,
      })) {
        if (!runErrors.includes(err)) runErrors.push(err);
      }
    }
    data.hyprland = {
      pid,
      workspace_before: wsBefore,
      workspace_after: wsAfter,
      workspace_switched: workspaceSwitched,
      verified_window: verifiedWindow,
      timed_out: timedOut,
      run_valid: runErrors.length === 0,
      run_errors: runErrors,
    };
    fs.writeFileSync(jsonOut, JSON.stringify(data, null, 2));
  }
  return { tag, modeName, targetName: target.name, pid, jsonOut, rawLog, stdoutLog, verifiedWindow, workspaceSwitched, timedOut, runErrors, data };
}

function buildApk(modeName, apk, settings, opts) {
  const defines = [...MODES[modeName].defines, ...opts.extraDefines, ...Object.entries(settings).map(([k, v]) => `${k}=${v}`)];
  const args = ['build', 'apk', '--profile', '--target-platform', 'android-arm64', '-t', BENCH_TEST,
    ...defines.flatMap((d) => ['--dart-define', d])];
  console.log(`\n[build] ${modeName}: ${opts.flutter} ${args.join(' ')}`);
  if (spawnSync(opts.flutter, args, { cwd: appDir, stdio: 'inherit' }).status !== 0) {
    throw new Error(`flutter build apk --profile failed for ${modeName}`);
  }
  fs.mkdirSync(path.dirname(apk), { recursive: true });
  fs.copyFileSync(path.join(appDir, 'build', 'app', 'outputs', 'flutter-apk', 'app-profile.apk'), apk);
}

export function screenIsUsable(power, window) {
  return /mWakefulness=Awake/.test(power) && !/(mDreamingLockscreen|isKeyguardShowing|mShowingLockscreen)=true/.test(window);
}

function runOnAndroid({ modeName, opts, run }) {
  const adb = (...args) => execFileSync(process.env.ADB || 'adb', ['-s', opts.device, ...args], { encoding: 'utf8', maxBuffer: 1 << 28 });
  const shell = (...args) => adb('shell', ...args).trim();
  const tag = ['android', modeName, opts.suite, ...(opts.repeat > 1 ? [`run${run}`] : [])].join('_');
  const jsonOut = path.join(opts.out, `${tag}.json`);
  const rawLog = path.join(opts.out, `${tag}.jsonl`);
  const stdoutLog = path.join(opts.out, `${tag}.stdout.log`);
  const apk = path.join(opts.out, 'bundles', `${modeName}_${opts.suite}.apk`);
  const folder = `/storage/emulated/0/Android/data/${ANDROID_APP}/files/bench`;
  const settings = {
    CANVELIS_BENCH_SUITE: opts.suite,
    CANVELIS_BENCH_OUT: `${folder}/result.json`,
    CANVELIS_BENCH_LOG: `${folder}/frames.jsonl`,
    CANVELIS_BENCH_EXIT: '1',
    CANVELIS_HEAVY_FULL_SCENES: `${opts.fullScenes}`,
  };
  if (!opts.skipBuild && run === 1) buildApk(modeName, apk, settings, opts);
  fs.rmSync(jsonOut, { force: true });
  if (!screenIsUsable(shell('dumpsys', 'power'), shell('dumpsys', 'window'))) {
    throw new Error('The device is locked or its screen is off');
  }
  const stayOn = shell('settings', 'get', 'global', 'stay_on_while_plugged_in');
  const runErrors = [];
  let timedOut = false;
  try {
    shell('settings', 'put', 'global', 'stay_on_while_plugged_in', '7');
    adb('install', '-r', '-d', apk);
    shell('mkdir', '-p', folder);
    shell('rm', '-rf', `${folder}/*`);
    adb('logcat', '-c');
    const thermalBefore = shell('dumpsys', 'battery').match(/temperature: (\d+)/)?.[1];
    console.log(`\n[run] ${tag} on ${opts.device}`);
    shell('am', 'start', '-n', `${ANDROID_APP}/.MainActivity`);
    const started = Date.now();
    do {
      sleepMs(2000);
      timedOut = (Date.now() - started) / 1000 > opts.timeoutSec;
    } while (!timedOut && spawnSync(process.env.ADB || 'adb', ['-s', opts.device, 'shell', 'pidof', ANDROID_APP]).status === 0);
    if (timedOut) runErrors.push('timed_out');
    fs.writeFileSync(stdoutLog, adb('logcat', '-d', '-s', 'flutter:V', 'AndroidRuntime:E', 'libc:F', 'DEBUG:F'));
    const thermalAfter = shell('dumpsys', 'battery').match(/temperature: (\d+)/)?.[1];
    for (const [from, to] of [['result.json', jsonOut], ['frames.jsonl', rawLog]]) {
      if (spawnSync(process.env.ADB || 'adb', ['-s', opts.device, 'pull', `${folder}/${from}`, to]).status !== 0) runErrors.push(`missing_${from}`);
    }
    console.log(`[run] ${tag} finished in ${((Date.now() - started) / 1000).toFixed(1)}s, battery ${thermalBefore} to ${thermalAfter} tenths of a degree`);
  } finally {
    shell('am', 'force-stop', ANDROID_APP);
    if (stayOn === 'null') shell('settings', 'delete', 'global', 'stay_on_while_plugged_in');
    else shell('settings', 'put', 'global', 'stay_on_while_plugged_in', stayOn);
  }
  const data = fs.existsSync(jsonOut) ? JSON.parse(fs.readFileSync(jsonOut, 'utf8')) : null;
  runErrors.push(...validateHeavyRun(data));
  return { tag, modeName, targetName: 'android', pid: null, jsonOut, rawLog, stdoutLog, verifiedWindow: null, workspaceSwitched: false, timedOut, runErrors, data };
}

export function validateHeavyRun(data) {
  const heavy = data?.workloads?.heavy;
  const errors = [];
  if (data?.error) errors.push(`heavy_failed: ${String(data.error).split('\n')[0]}`);
  if (heavy?.completed !== true) errors.push('heavy_not_completed');
  return [...errors, ...(heavy?.problems ?? []).filter((problem) => !data?.error?.startsWith(problem))];
}

export function heavyRows(datas) {
  const middle = (values) => values.toSorted((a, b) => a - b)[Math.floor((values.length - 1) / 2)] ?? null;
  const runs = datas.map((data) => data?.workloads?.heavy?.spaces ?? {});
  const rows = [];
  for (const [space, variants] of Object.entries(runs[0] ?? {})) {
    for (const [content, result] of Object.entries(variants)) {
      for (const action of Object.keys(result.actions)) {
        const scores = runs.map((spaces) => spaces[space]?.[content]?.actions?.[action]).filter(Boolean);
        const time = (name) => middle(scores.map((score) => score.frame_time[name]).filter((us) => us !== null));
        const p95s = scores.map((score) => score.frame_time.p95_us).filter((us) => us !== null);
        const video = action === 'write' ? runs.map((spaces) => spaces[space]?.[content]?.video) : [];
        const total = (name) => {
          const sums = {};
          for (const score of scores) {
            for (const [key, count] of Object.entries(score[name])) sums[key] = (sums[key] ?? 0) + count;
          }
          return sums;
        };
        rows.push({
          space,
          content,
          action,
          runs: scores.length,
          ...(video.some(Array.isArray) ? { video: video.flatMap((pairs) => pairs?.length ? pairs : [null]) } : {}),
          frames: middle(scores.map((score) => score.frames)),
          p50_us: time('p50_us'),
          p95_us: time('p95_us'),
          p99_us: time('p99_us'),
          max_us: time('max_us'),
          late_frames: middle(scores.map((score) => score.late_frames)),
          memory_peak_bytes: middle(scores.map((score) => score.memory_peak_bytes).filter((bytes) => bytes !== null)),
          blank_frames: Math.max(...scores.map((score) => score.blank_frames)),
          missing_samples: Math.max(...scores.map((score) => score.missing_samples)),
          ink_paths: total('ink_paths'),
          reasons: { ...total('recorded_reasons'), ...total('worked_out_reasons') },
          change_shown_p95_us: middle(scores.map((score) => score.change_shown?.p95_us ?? null).filter((us) => us !== null)),
          p95_spread: p95s.length > 1 ? (Math.max(...p95s) - Math.min(...p95s)) / Math.min(...p95s) : null,
        });
      }
    }
  }
  return rows;
}

export function heavyTable(rows) {
  const ms = (us) => (us === null ? '–' : (us / 1000).toFixed(1));
  const shares = (counts) => {
    const all = Object.values(counts).reduce((a, b) => a + b, 0);
    return Object.entries(counts)
      .sort((a, b) => b[1] - a[1])
      .map(([name, count]) => `${name} ${count === all ? 100 : Math.min(99, Math.max(1, Math.round((count / all) * 100)))}%`)
      .join(', ') || '–';
  };
  const head = ['Canvas', 'Content', 'Action', 'Frames', 'Middle ms', '95% ms', '99% ms', 'Longest ms', 'Late', 'Memory MB', 'Blank', 'Path',
    'Why not the fast path', '95% between runs', 'Change shown 95% ms'];
  const showVideo = rows.some((row) => row.video);
  if (showVideo) head.push('Video gap p95 ms (save / idle)');
  const pair = (sample) => {
    const save = sample?.save_gap?.p95_us;
    const idle = sample?.control_gap?.p95_us;
    return save > 0 && idle > 0 ? `${ms(save)} / ${ms(idle)}` : 'missing';
  };
  const lines = rows.map((row) => [
    row.space, row.content, row.action, row.frames, ms(row.p50_us), ms(row.p95_us), ms(row.p99_us), ms(row.max_us), row.late_frames,
    row.memory_peak_bytes === null ? '–' : Math.round(row.memory_peak_bytes / 1048576), row.blank_frames, shares(row.ink_paths),
    shares(row.reasons), row.p95_spread === null ? '–' : `${(row.p95_spread * 100).toFixed(1)}%`,
    ms(row.change_shown_p95_us),
    ...(showVideo ? [row.video?.map(pair).join(', ') ?? '–'] : []),
  ]);
  return [head, head.map(() => '---'), ...lines].map((cells) => `| ${cells.join(' | ')} |`).join('\n') + '\n';
}

function checkExportParity(runs) {
  const byTarget = {};
  for (const r of runs) {
    const exp = r.data?.workloads?.exports;
    if (!exp) continue;
    (byTarget[r.targetName] ??= {})[r.modeName] = exp;
  }
  const parity = {};
  for (const [targetName, modes] of Object.entries(byTarget)) {
    const baseline = modes.vello_direct ?? Object.values(modes)[0];
    const mismatches = [];
    for (const [modeName, exp] of Object.entries(modes)) {
      for (const key of ['cnvl_fnv1a64', 'pdf_fnv1a64', 'svg_fnv1a64', 'png_rgba_fnv1a64', 'png_width', 'png_height']) {
        if (exp[key] !== baseline[key]) {
          mismatches.push({ mode: modeName, field: key, expected: baseline[key], actual: exp[key] });
        }
      }
    }
    parity[targetName] = {
      pass: mismatches.length === 0 && Object.keys(modes).length > 0,
      compared_modes: Object.keys(modes),
      mismatches,
    };
  }
  return parity;
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  fs.mkdirSync(opts.out, { recursive: true });
  const bundlesRoot = path.join(opts.out, 'bundles');

  if (!opts.skipBuild && !opts.device) {
    for (const modeName of opts.modes) {
      buildMode(modeName, path.join(bundlesRoot, modeName), opts);
    }
  }

  const runs = [];
  for (let run = 1; run <= opts.repeat; run++) {
    for (const target of opts.targets) {
      for (const modeName of opts.modes) {
        runs.push(opts.device
          ? runOnAndroid({ modeName, opts, run })
          : runOnHyprland({ modeName, target, bundleDir: path.join(bundlesRoot, modeName), opts, run }));
      }
    }
  }
  if (HEAVY_SUITES.has(opts.suite)) {
    for (const group of new Set(runs.map((r) => `${r.targetName}_${r.modeName}`))) {
      const rows = heavyRows(runs.filter((r) => `${r.targetName}_${r.modeName}` === group && r.data).map((r) => r.data));
      const file = path.join(opts.out, `${opts.suite}_${group}`);
      fs.writeFileSync(`${file}.rows.json`, JSON.stringify(rows, null, 2));
      fs.writeFileSync(`${file}.md`, heavyTable(rows));
      console.log(`\n${heavyTable(rows)}\n[table] ${file}.md`);
    }
  }

  const exportParity = opts.suite === 'full' ? checkExportParity(runs) : null;
  const summaryPath = path.join(opts.out, `summary_${opts.suite}.json`);
  fs.writeFileSync(
    summaryPath,
    JSON.stringify(
      {
        timestamp_utc: new Date().toISOString(),
        suite: opts.suite,
        export_parity: exportParity,
        runs: runs.map((r) => ({
          tag: r.tag,
          pid: r.pid,
          json: r.jsonOut,
          stdout: r.stdoutLog,
          raw_log: r.rawLog,
          verified_window: r.verifiedWindow,
          workspace_switched: r.workspaceSwitched,
          timed_out: r.timedOut,
          run_valid: r.runErrors.length === 0,
          run_errors: r.runErrors,
          hardware: r.data?.hardware ?? null,
        })),
      },
      null,
      2,
    ),
  );
  console.log(`\n[done] summary written to ${summaryPath}`);
  if (exportParity) console.log('[export_parity]', JSON.stringify(exportParity));
  const failedRuns = runs.filter((r) => r.runErrors.length > 0);
  const failedParity = exportParity
    ? Object.entries(exportParity).filter(([, p]) => !p.pass)
    : [];
  if (failedRuns.length > 0 || failedParity.length > 0) {
    console.error(
      '[error] integrity check failed:',
      JSON.stringify({
        failed_runs: failedRuns.map((r) => ({ tag: r.tag, errors: r.runErrors })),
        failed_parity: failedParity.map(([t, p]) => ({ target: t, mismatches: p.mismatches })),
      }),
    );
    process.exit(1);
  }
}

export function validateSoakRun(
  data,
  {
    workspaceSwitched,
    timedOut,
    verifiedWindow,
    expectedWorkspace,
    expectedWorkload = null,
    expectedMinutes = null,
    rawLogPath = null,
  },
) {
  const errors = [];
  const finite = (v) => typeof v === 'number' && Number.isFinite(v);
  if (workspaceSwitched) errors.push('workspace_switched');
  if (timedOut) errors.push('timed_out');
  if (!verifiedWindow || verifiedWindow.workspace !== expectedWorkspace) {
    errors.push('window_not_verified');
  }
  const soak = data?.workloads?.soak;
  if (!soak) {
    errors.push('missing_soak_workload');
    return errors;
  }
  if (soak.completed !== true) errors.push('soak_not_completed');
  if (soak.stopped_for_safety === true) errors.push('soak_stopped_for_safety');
  if (expectedWorkload && soak.workload !== expectedWorkload) {
    errors.push('soak_wrong_workload');
  }
  if (!finite(soak.cycles) || !(soak.cycles > 0)) errors.push('soak_zero_cycles');
  if (!finite(soak.samples_count) || !(soak.samples_count >= 2)) {
    errors.push('soak_insufficient_samples');
  }
  if (expectedMinutes != null) {
    const minSeconds = expectedMinutes * 60;
    if (!finite(soak.elapsed_seconds) || soak.elapsed_seconds < minSeconds) {
      errors.push('soak_short_duration');
    }
  }
  const mem = soak.memory_summary;
  if (
    !mem ||
    !finite(mem.samples) ||
    mem.samples < 2 ||
    !finite(mem.start_bytes) ||
    !finite(mem.end_bytes) ||
    !finite(mem.peak_bytes) ||
    !finite(mem.delta_bytes)
  ) {
    errors.push('soak_missing_memory_summary');
  }
  const exp = soak.expected_frames;
  const mat = soak.matched_frames;
  const amb = soak.ambiguous_frames;
  const unm = soak.unmatched_frames;
  const cb = soak.callback_matched_frames;
  if (!finite(exp) || exp <= 0 || !finite(mat) || mat <= 0 || !finite(amb) || !finite(unm)) {
    errors.push('soak_missing_frame_counts');
  } else {
    if (amb !== 0) errors.push('soak_ambiguous_frames');
    if (unm !== 0) errors.push('soak_unmatched_frames');
    if (mat !== exp || exp - mat - amb !== unm) errors.push('soak_frame_count_mismatch');
    if (!finite(cb) || cb !== mat) errors.push('soak_callback_count_mismatch');
  }
  if (!finite(soak.dropped_latencies) || soak.dropped_latencies !== 0) {
    errors.push('soak_dropped_latencies');
  }
  const paths = soak.total_ink_paths;
  if (!paths || typeof paths !== 'object') {
    errors.push('soak_missing_ink_paths');
  } else {
    let pathTotal = 0;
    for (const [k, v] of Object.entries(paths)) {
      if (!finite(v) || v < 0) {
        errors.push('soak_invalid_ink_path_count');
        break;
      }
      if (NO_PATH.has(k) && v > 0) errors.push('soak_unknown_ink_path');
      pathTotal += v;
    }
    if (finite(mat) && pathTotal !== mat) errors.push('soak_ink_path_count_mismatch');
  }
  if (rawLogPath) {
    if (!fs.existsSync(rawLogPath)) {
      errors.push('soak_missing_raw_log');
    } else {
      const lines = fs
        .readFileSync(rawLogPath, 'utf8')
        .split('\n')
        .filter((l) => l.trim().length > 0);
      if (!finite(soak.samples_count) || lines.length !== soak.samples_count) {
        errors.push('soak_raw_log_row_mismatch');
      }
    }
  }
  return errors;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
