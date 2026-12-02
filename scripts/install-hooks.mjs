import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const result = spawnSync('git', ['config', 'core.hooksPath', '.githooks'], {
  cwd: repoRoot,
  encoding: 'utf8',
});

if (result.error) {
  console.error(`install-hooks: failed to run git: ${result.error.message}`);
  process.exitCode = 1;
} else if (result.status !== 0) {
  console.error(`install-hooks: git config failed: ${(result.stderr || result.stdout).trim()}`);
  process.exitCode = result.status ?? 1;
} else {
  console.log(`Configured git core.hooksPath=.githooks for ${repoRoot}`);
  console.log('Active hooks: pre-commit and pre-merge-commit (refuse production and staging), commit-msg (attribution check), pre-push (refuses production and staging, then local gates).');
}
