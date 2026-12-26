import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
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
  const named = run('ink_latency_test.dart', 'canvas_core_benchmark_test.dart');
  assert.equal(named.status, 0);
  assert.match(named.stdout, /ink_latency_test.dart.*PASS/s);
  assert.match(named.stdout, /drive --profile .*canvas_core_benchmark_test.dart/);
  assert.doesNotMatch(named.stdout, /core_smoke/);
  assert.notEqual(run('missing_test.dart').status, 0);
});
