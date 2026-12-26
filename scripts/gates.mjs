import { spawnSync } from 'node:child_process';
import { readdirSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function appTests(part) {
  if (!part) return '';
  const [index, count] = part.split('/').map(Number);
  if (!(index >= 1 && index <= count)) throw new Error(`TEST_PART must look like 1/3, not ${part}`);
  return readdirSync(path.join(repoRoot, 'app/test'), { recursive: true })
    .filter((file) => file.endsWith('_test.dart'))
    .sort()
    .filter((_, i) => i % count === index - 1)
    .map((file) => ` "test/${file}"`)
    .join('');
}

const STEPS = [
  { name: 'script tests', cmd: 'node --test "scripts/*.test.mjs" "packaging/**/*.test.mjs"' },
  { name: 'rust core', cmd: 'cargo test --workspace --manifest-path app/rust/Cargo.toml' },
  { name: 'rust lint', cmd: 'cargo clippy --workspace --manifest-path app/rust/Cargo.toml --all-targets -- -D warnings' },
  { name: 'flutter analyze', cmd: 'cd app && flutter analyze' },
  { name: 'flutter test', cmd: `cargo build --release --lib --manifest-path app/rust/Cargo.toml && cd app && flutter test${appTests(process.env.TEST_PART)}` },
];

const wanted = process.argv.slice(2);
const unknown = wanted.filter((name) => !STEPS.some((step) => step.name === name));
if (unknown.length) throw new Error(`No such step: ${unknown.join(', ')}`);
const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));
const rows = [];
for (const step of STEPS.filter(({ name }) => !wanted.length || wanted.includes(name))) {
  const started = Date.now();
  const r = spawnSync(step.cmd, { cwd: repoRoot, env, shell: true, stdio: 'inherit' });
  rows.push({ step: step.name, result: r.status === 0 ? 'PASS' : 'FAIL', seconds: ((Date.now() - started) / 1000).toFixed(1) });
}

console.log('\n| Step | Result | Seconds |\n| --- | --- | --- |');
for (const r of rows) console.log(`| ${r.step} | ${r.result} | ${r.seconds} |`);
process.exitCode = rows.some((r) => r.result === 'FAIL') ? 1 : 0;
