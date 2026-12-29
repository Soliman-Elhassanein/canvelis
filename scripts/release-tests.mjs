import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, rmSync, symlinkSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const app = fileURLToPath(new URL('../app/', import.meta.url));
const files = readdirSync(path.join(app, 'integration_test'), { recursive: true }).filter((file) => file.endsWith('_test.dart')).sort();
const timing = /_(benchmark|perf)_test\.dart$|^(ink_latency|local_files|manual_run|runs)_test\.dart$/;
const profilePixels = new Set(['selection_repair_test.dart', 'vello_mixed_pixel_test.dart']);
const names = process.argv.slice(2);
const profileTests = new Set(['active_geometry_test.dart', 'canvas_core_benchmark_test.dart', 'live_stroke_breakdown_test.dart', 'vello_profile_benchmark_test.dart']);
const selected = names.length ? names : files.filter((file) => {
  const name = path.basename(file);
  return !profileTests.has(name) && !timing.test(name);
});
for (const file of selected) {
  if (!files.includes(file)) throw new Error(`Unknown integration test: ${file}`);
}

const options = {
  'active_geometry_test.dart': ['--dart-define=CANVELIS_ACTIVE_GEOMETRY=true'],
  'open_in_place_test.dart': names.length ? [] : ['--name', 'opening an outside file|lost or changed file'],
  'vello_test.dart': ['--dart-define=CANVELIS_VELLO_DIRECT=off'],
  'vello_motion_pixel_test.dart': ['--dart-define=CANVELIS_VELLO_DIRECT=force'],
  'vello_texture_test.dart': ['--dart-define=CANVELIS_VELLO_DIRECT=force'],
  'websites_test.dart': ['--plain-name', 'passkey'],
};

const root = mkdtempSync(path.join(tmpdir(), 'canvelis-release-'));
const rows = [];
try {
  const cache = process.env.XDG_CACHE_HOME || path.join(homedir(), '.cache');
  const build = path.resolve(cache, 'canvelis-build');
  mkdirSync(build, { recursive: true });
  for (const file of selected) {
    const env = { ...process.env };
    const name = path.basename(file);
    const home = mkdtempSync(path.join(root, name));
    for (const kind of ['CACHE', 'DATA', 'CONFIG']) {
      env[`XDG_${kind}_HOME`] = path.join(home, kind);
      mkdirSync(env[`XDG_${kind}_HOME`]);
    }
    symlinkSync(build, path.join(env.XDG_CACHE_HOME, 'canvelis-build'));
    const target = `integration_test/${file}`;
    const args = profileTests.has(name) || profilePixels.has(name)
      ? ['drive', '--profile', '--driver=test_driver/integration_test.dart', `--target=${target}`, '-d', 'linux']
      : ['test', target, '-d', 'linux'];
    args.push(...(options[name] ?? []));
    const { status, error } = spawnSync('flutter', args, { cwd: app, env, stdio: 'inherit' });
    if (error) console.error(error.message);
    rows.push({ file, result: status === 0 ? 'PASS' : 'FAIL' });
  }
} finally {
  rmSync(root, { recursive: true, force: true });
}
console.table(rows);
process.exitCode = rows.some((row) => row.result === 'FAIL') ? 1 : 0;
