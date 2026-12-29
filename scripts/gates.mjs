import { spawn } from 'node:child_process';
import { readdirSync, realpathSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

export function appTests(part) {
  if (!part) return [];
  const [index, count] = part.split('/').map(Number);
  if (!/^[1-9]\d*\/[1-9]\d*$/.test(part) || index > count) throw new Error(`TEST_PART must look like 1/3, not ${part}`);
  const files = readdirSync(path.join(repoRoot, 'app/test'), { recursive: true })
    .filter((file) => file.endsWith('_test.dart'))
    .sort((a, b) => {
      const left = path.basename(a), right = path.basename(b);
      if (left === right) return a < b ? -1 : a > b ? 1 : 0;
      return left < right ? -1 : 1;
    });
  const longest = files.find((file) => path.basename(file) === 'pdf_window_test.dart');
  if (count === 1 || !longest) return files.filter((_, i) => i % count === index - 1);
  if (index === count) return [longest];
  return files.filter((file) => file !== longest).filter((_, i) => i % (count - 1) === index - 1);
}

const manifest = '--manifest-path app/rust/Cargo.toml';

export function flutterTests(part, cpus = availableParallelism()) {
  const files = appTests(part);
  if (part && files.length === 0) throw new Error(`Empty test shard ${part} would run the entire suite`);
  return flutterCommand(part ? files : null, cpus);
}

export function flutterCommand(files, cpus) {
  if (files?.length === 0) throw new Error('Empty test shard would run the entire suite');
  const limit = Math.min(6, Math.max(1, Math.floor(cpus / 2)));
  const recorder = !files || files.some((file) => ['recorder_test.dart', 'recorder_minimize_test.dart'].includes(path.basename(file)));
  const build = `cargo build --release --lib ${manifest}`;
  const silent = `cargo rustc --release --lib --crate-type cdylib ${manifest} --features silent-audio --target-dir app/rust/target/recorder --config "build.build-dir='app/rust/target'"`;
  const tests = (files ?? []).map((file) => ` "test/${file}"`).join('');
  return `${build}${recorder ? ' && ' + silent : ''} && cd app && flutter test --dart-define=CANVELIS_VELLO_GPU=false --concurrency=${limit}${recorder ? ' --dart-define=RECORDER_TEST=true' : ''}${tests}`;
}

const STEPS = [
  { name: 'script tests', cmd: 'node --test "scripts/*.test.mjs" "packaging/**/*.test.mjs"' },
  { name: 'rust core', cmd: `cargo test --workspace ${manifest} && cargo test ${manifest} --lib --features silent-audio recorder::tests`, queue: 'gpu' },
  { name: 'rust lint', cmd: 'cargo clippy --workspace --manifest-path app/rust/Cargo.toml --all-targets -- -D warnings' },
  { name: 'flutter analyze', cmd: 'cd app && flutter analyze' },
  { name: 'flutter test', cmd: flutterTests(process.env.TEST_PART), queue: 'gpu' },
];

const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));

async function runStep(step, parallel) {
  const started = Date.now();
  const output = [];
  const child = spawn(step.cmd, { cwd: repoRoot, env, shell: true, stdio: parallel ? ['ignore', 'pipe', 'pipe'] : 'inherit' });
  if (parallel) {
    child.stdout.on('data', (chunk) => output.push(chunk));
    child.stderr.on('data', (chunk) => output.push(chunk));
  }
  child.on('error', (error) => console.error(error));
  const status = await new Promise((resolve) => child.on('close', resolve));
  if (output.length) process.stdout.write(Buffer.concat(output));
  return { step: step.name, result: status === 0 ? 'PASS' : 'FAIL', seconds: ((Date.now() - started) / 1000).toFixed(1) };
}

export function runSteps(steps) {
  const parallel = !env.GITHUB_ACTIONS && steps.length > 1;
  const queues = new Map();
  return Promise.all(steps.map((step) => {
    const queue = parallel ? (step.queue ?? step.name) : 'all';
    const previous = queues.get(queue) ?? Promise.resolve();
    const next = previous.then(() => runStep(step, parallel));
    queues.set(queue, next);
    return next;
  }));
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const wanted = process.argv.slice(2);
  const unknown = wanted.filter((name) => !STEPS.some((step) => step.name === name));
  if (unknown.length) throw new Error(`No such step: ${unknown.join(', ')}`);
  const rows = await runSteps(STEPS.filter(({ name }) => !wanted.length || wanted.includes(name)));
  console.log('\n| Step | Result | Seconds |\n| --- | --- | --- |');
  for (const r of rows) console.log(`| ${r.step} | ${r.result} | ${r.seconds} |`);
  process.exitCode = rows.some((r) => r.result === 'FAIL') ? 1 : 0;
}
