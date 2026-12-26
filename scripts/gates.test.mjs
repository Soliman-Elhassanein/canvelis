import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

const read = (file) => readFileSync(new URL(file, import.meta.url), 'utf8');

test('GitHub runs every step of the gates and every part of the app tests', () => {
  const workflow = read('../.github/workflows/gates.yml');
  const steps = [...read('gates.mjs').matchAll(/\{ name: '([^']+)', cmd:/g)].map((match) => match[1]);
  assert.ok(steps.length > 0);
  for (const step of steps) assert.ok(workflow.includes(`"${step}"`), `${step} is missing from gates.yml`);

  const parts = [...workflow.matchAll(/part: (\d+)\/(\d+)/g)].map((match) => [Number(match[1]), Number(match[2])]);
  assert.deepEqual(parts, parts.map((_, i) => [i + 1, parts.length]));
});
