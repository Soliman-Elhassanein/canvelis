import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// The gate every change must pass. The pre-push hook and the Gates workflow on GitHub both run it.
// When the app gets a new build, lint or test command, add it to STEPS.
const STEPS = [
  { name: 'script tests', cmd: 'node --test "scripts/*.test.mjs" "packaging/**/*.test.mjs"' },
  { name: 'rust core', cmd: 'cargo test --workspace --manifest-path app/rust/Cargo.toml' },
  { name: 'rust lint', cmd: 'cargo clippy --workspace --manifest-path app/rust/Cargo.toml --all-targets -- -D warnings' },
  { name: 'flutter analyze', cmd: 'cd app && flutter analyze' },
  { name: 'flutter test', cmd: 'cargo build --release --lib --manifest-path app/rust/Cargo.toml && cd app && flutter test' },
];

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));
const rows = [];
for (const step of STEPS) {
  const started = Date.now();
  const r = spawnSync(step.cmd, { cwd: repoRoot, env, shell: true, stdio: 'inherit' });
  rows.push({ step: step.name, result: r.status === 0 ? 'PASS' : 'FAIL', seconds: ((Date.now() - started) / 1000).toFixed(1) });
}

console.log('\n| Step | Result | Seconds |\n| --- | --- | --- |');
for (const r of rows) console.log(`| ${r.step} | ${r.result} | ${r.seconds} |`);
process.exitCode = rows.some((r) => r.result === 'FAIL') ? 1 : 0;
