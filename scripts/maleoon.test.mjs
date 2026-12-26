import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync, realpathSync } from 'node:fs';
import { test } from 'node:test';

test('Android canvas_vello uses the patched wgpu-hal. Check the Maleoon crash again on a device before changing or dropping the copy.', () => {
  const { packages, resolve } = JSON.parse(execFileSync('cargo', [
    'metadata', '--format-version', '1', '--locked', '--filter-platform', 'aarch64-linux-android',
  ], { cwd: new URL('../app/rust/', import.meta.url), encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 }));

  const dependencies = new Map(resolve.nodes.map(node => [node.id, node.dependencies]));
  const reachable = new Set([packages.find(pkg => pkg.name === 'canvas_vello').id]);
  for (const id of reachable) {
    for (const dependency of dependencies.get(id)) reachable.add(dependency);
  }
  const matches = packages.filter(pkg => reachable.has(pkg.id) && pkg.name === 'wgpu-hal');
  assert.equal(matches.length, 1);
  const [hal] = matches;
  assert.equal(hal.version, '30.0.2');
  assert.equal(hal.source, null);
  const vendor = new URL('../app/vendor/wgpu-hal/', import.meta.url);
  assert.equal(realpathSync(hal.manifest_path), realpathSync(new URL('Cargo.toml', vendor)));
  const device = readFileSync(new URL('src/vulkan/device.rs', vendor), 'utf8').replaceAll('\r\n', '\n');
  assert.equal(createHash('sha256').update(device).digest('hex'),
    '4025ab16ec5766b6de90f18035acd104888dd05524d9382129c63b54523f5268');
});
