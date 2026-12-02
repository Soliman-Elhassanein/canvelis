import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));

function setup(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'branch-hooks-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const repo = path.join(dir, 'repo');
  const git = (...args) => spawnSync('git', args, { cwd: repo, env, encoding: 'utf8' });
  const ok = (...args) => {
    const r = git(...args);
    assert.equal(r.status, 0, r.stderr);
    return r;
  };
  fs.mkdirSync(repo);
  ok('init', '-q', '-b', 'work');
  ok('config', 'user.name', 'Test');
  ok('config', 'user.email', 'test@example.invalid');
  ok('commit', '-q', '--allow-empty', '-m', 'Start');
  ok('branch', 'staging');
  ok('branch', 'production');
  ok('init', '-q', '--bare', '../remote.git');
  ok('remote', 'add', 'origin', '../remote.git');
  const hooks = path.join(repo, '.githooks');
  fs.mkdirSync(hooks);
  for (const name of ['pre-commit', 'pre-merge-commit', 'pre-push']) {
    fs.copyFileSync(path.join(repoRoot, '.githooks', name), path.join(hooks, name));
    fs.chmodSync(path.join(hooks, name), 0o755);
  }
  fs.mkdirSync(path.join(repo, 'scripts'));
  fs.writeFileSync(path.join(repo, 'scripts', 'gates.mjs'), '');
  ok('config', 'core.hooksPath', '.githooks');
  return { git, ok };
}

for (const branch of ['production', 'staging']) {
  test(`${branch} refuses direct commits, merges and pushes`, (t) => {
    const { git, ok } = setup(t);
    ok('commit', '-q', '--allow-empty', '-m', 'Work');
    ok('switch', '-q', branch);
    assert.match(git('commit', '--allow-empty', '-m', 'Direct').stderr, /Refusing commit/);
    assert.match(git('merge', '--no-ff', '--no-edit', 'work').stderr, /Refusing commit/);
    assert.equal(ok('rev-list', '--count', branch).stdout.trim(), '1');
    for (const refspec of [`work:${branch}`, `:${branch}`]) {
      ok('push', '-q', '--no-verify', '-f', 'origin', `production:${branch}`);
      assert.match(git('push', 'origin', refspec).stderr, /Refusing push/);
    }
  });
}

test('work branches allow commits, merges and pushes', (t) => {
  const { ok } = setup(t);
  ok('switch', '-q', '-c', 'other');
  ok('commit', '-q', '--allow-empty', '-m', 'Other');
  ok('switch', '-q', 'work');
  ok('merge', '-q', '--no-ff', '--no-edit', 'other');
  ok('push', '-q', 'origin', 'work');
});

test('every hook is saved as executable', () => {
  const r = spawnSync('git', ['ls-files', '-s', '.githooks'], { cwd: repoRoot, env, encoding: 'utf8' });
  const entries = r.stdout.trim().split('\n');
  assert.ok(entries.length >= 4);
  for (const entry of entries) assert.match(entry, /^100755 /);
});
