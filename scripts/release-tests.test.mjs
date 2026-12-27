import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

test('release checks keep going after failure and timings run only by name', (t) => {
  const bin = mkdtempSync(path.join(tmpdir(), 'release-test-'));
  t.after(() => rmSync(bin, { recursive: true, force: true }));
  const flutter = path.join(bin, 'flutter');
  writeFileSync(flutter, 'echo "run $*"\ntouch "$XDG_CACHE_HOME/canvelis-build/engine" || exit 1\ncase "$*" in *core_smoke_test.dart*) exit 1;; esac\n');
  chmodSync(flutter, 0o700);
  const script = fileURLToPath(new URL('release-tests.mjs', import.meta.url));
  const run = (...args) => spawnSync(process.execPath, [script, ...args], {
    env: { ...process.env, XDG_CACHE_HOME: bin, PATH: bin + path.delimiter + process.env.PATH },
    encoding: 'utf8',
  });
  const all = run();
  assert.equal(all.status, 1);
  assert.ok(existsSync(path.join(bin, 'canvelis-build', 'engine')));
  assert.match(all.stdout, /core_smoke_test.dart.*FAIL.*selection_test.dart.*PASS/s);
  assert.doesNotMatch(all.stdout, /benchmark|manual_run|ink_latency|brand_experience_perf|local_files|runs_test/);
  assert.match(all.stdout, /websites_test.dart .*passkey/);
  const files = readdirSync(new URL('../app/integration_test', import.meta.url), { recursive: true })
    .filter((file) => file.endsWith('_test.dart') && !/_(benchmark|perf)_test\.dart$/.test(file))
    .filter((file) => !['ink_latency', 'local_files', 'manual_run', 'runs'].includes(path.basename(file, '_test.dart')));
  assert.deepEqual([...all.stdout.matchAll(/^run test integration_test\/(\S+)/gm)].map((m) => m[1]), files.sort());
  const named = run('ink_latency_test.dart', 'canvas_core_benchmark_test.dart');
  assert.equal(named.status, 0);
  assert.match(named.stdout, /ink_latency_test.dart.*PASS/s);
  assert.match(named.stdout, /drive --profile .*canvas_core_benchmark_test.dart/);
  assert.doesNotMatch(named.stdout, /core_smoke/);
  assert.notEqual(run('missing_test.dart').status, 0);
});

test('nested release tests retain filters, rendering modes and profile drivers', (t) => {
  const root = mkdtempSync(path.join(tmpdir(), 'release-tree-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const script = path.join(root, 'scripts/release-tests.mjs');
  mkdirSync(path.dirname(script));
  copyFileSync(new URL('release-tests.mjs', import.meta.url), script);
  const dir = path.join(root, 'app/integration_test/nested');
  mkdirSync(dir, { recursive: true });
  for (const file of ['vello_texture_test', 'websites_test', 'ink_latency_test', 'canvas_core_benchmark_test', 'helper']) {
    writeFileSync(path.join(dir, file + '.dart'), '');
  }
  const flutter = path.join(root, 'flutter');
  writeFileSync(flutter, 'echo "run $*"\n', { mode: 0o700 });
  const run = (...args) => spawnSync(process.execPath, [script, ...args], {
    env: { ...process.env, XDG_CACHE_HOME: root, PATH: root + path.delimiter + process.env.PATH },
    encoding: 'utf8',
  });
  const all = run();
  assert.equal(all.status, 0, all.stderr);
  assert.match(all.stdout, /nested\/vello_texture_test.dart .*DIRECT=force/);
  assert.match(all.stdout, /nested\/websites_test.dart .*passkey/);
  assert.doesNotMatch(all.stdout, /ink_latency|benchmark|helper/);
  const profile = run('nested/canvas_core_benchmark_test.dart');
  assert.equal(profile.status, 0, profile.stderr);
  assert.match(profile.stdout, /drive --profile .*--target=integration_test\/nested\/canvas_core_benchmark_test.dart/);
});
