import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

const app = new URL('../app/', import.meta.url);
const source = new URL('ios/Runner/VelloTexture.swift', app);

function only(matches) {
  const items = [...matches];
  assert.equal(items.length, 1);
  return items[0];
}

for (const platform of ['ios', 'macos']) {
  test(`${platform} Runner compiles the shared Vello texture exactly once`, () => {
    const root = new URL(`${platform}/`, app);
    const project = readFileSync(new URL('Runner.xcodeproj/project.pbxproj', root), 'utf8')
      .replaceAll(/\/\*.*?\*\//g, '');
    const [, file, path] = only(project.matchAll(
      /([A-F0-9]{24})\s*=\s*\{isa = PBXFileReference;[^}]*?path = "?([^";]*VelloTexture\.swift)"?; sourceTree = "<group>";/g,
    ));
    assert.equal(new URL(path, new URL('Runner/', root)).href, source.href);
    const objects = [...project.matchAll(/([A-F0-9]{24})\s*=\s*\{\s*isa = (\w+);([^}]+)\};/g)];
    const find = (type, pattern) => only(objects.filter(([, , kind, body]) => kind === type && pattern.test(body)));
    const [, , , group] = find('PBXGroup', /path = Runner;/);
    assert.ok(group.includes(file));
    const [, build] = find('PBXBuildFile', new RegExp(`fileRef = ${file}\\s*;`));
    const [, phase, , files] = find('PBXSourcesBuildPhase', new RegExp(build));
    assert.equal(files.split(build).length, 2);
    const [, , , runner] = find('PBXNativeTarget', /name = Runner;/);
    assert.ok(runner.includes(phase));
  });
}

test('Vello textures use each Flutter registrar and matching Metal device', () => {
  assert.equal(existsSync(new URL('macos/Runner/VelloTexture.swift', app)), false);
  const swift = readFileSync(source, 'utf8');
  const branches = [...swift.matchAll(/#if os\(iOS\)([^#]+)#else([^#]+)#endif/g)];
  const ios = branches.map(match => match[1]).join('');
  const mac = branches.map(match => match[2]).join('');
  assert.match(ios, /import Flutter\b/);
  assert.match(ios, /extension VelloTexturePlugin: FlutterPlugin/);
  assert.match(ios, /static func register\(with registrar: FlutterPluginRegistrar\)/);
  assert.match(ios, /registrar\.textures\(\)/);
  assert.match(ios, /registrar\.addMethodCallDelegate/);
  assert.match(ios, /guard let device = MTLCreateSystemDefaultDevice\(\)/);
  assert.ok(ios.includes('expectedRegistryId != 0 && device.registryID != expectedRegistryId'));
  assert.match(mac, /import FlutterMacOS/);
  assert.match(mac, /typealias VelloTextureChannel = VelloTexturePlugin/);
  assert.match(mac, /init\(engine: FlutterEngine\)/);
  assert.match(mac, /engine\.registrar\(forPlugin: "VelloTextureChannel"\)\.textures/);
  assert.match(mac, /channel\.setMethodCallHandler \{ \[weak self\]/);
  assert.match(mac, /MTLCopyAllDevices\(\)/);
  assert.match(mac, /expectedRegistryId != 0\s*\? devices\.first.*registryID == expectedRegistryId.*\s*: MTLCreateSystemDefaultDevice\(\)/);
  assert.ok(mac.includes('device.isHeadless && MTLCreateSystemDefaultDevice()?.registryID != device.registryID'));
});
