import 'dart:convert';
import 'dart:io';

import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/runtime/runtime.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final runtime = platformExtensionRuntime()!;
  late Directory folder;
  late File entry;

  setUpAll(() => RustLib.init());
  setUp(() {
    folder = Directory.systemTemp.createTempSync('canvelis-lua-');
    entry = File('${folder.path}/main.lua');
  });
  tearDown(() => folder.deleteSync(recursive: true));

  Future<ExtensionManifest> inspect(String source, {String permission = 'map.create'}) {
    entry.writeAsStringSync(source);
    File('${folder.path}/manifest.json').writeAsStringSync(jsonEncode({
      'id': 'test.tools',
      'name': 'Tools',
      'version': '1.0',
      'api': 1,
      'entry': 'main.lua',
      'permissions': [permission],
    }));
    return runtime.inspect(folder.path);
  }

  Future<ExtensionInstance> load(String source) async {
    final instance = await runtime.load(folder.path, await inspect(source));
    addTearDown(instance.close);
    return instance;
  }

  Matcher fault(ExtensionProblem problem) =>
      throwsA(isA<ExtensionFault>().having((error) => error.problem, 'problem', problem));

  const go = CommandCall('go');
  const command = '''
    canvelis.command{id="go", title="Go", menus={"more","pdf"}, shortcut="ctrl+alt+j", run=function()
      local status, value = canvelis.preference.get{key="layout"}
      assert(status == "ready")
      canvelis.map.create{layout=value, root={heading="Journey", children={{heading="Tickets"}}}}
    end}
  ''';

  test('review covers both files and rejects unknown permissions before executing Lua', () async {
    await expectLater(inspect('', permission: 'network'), fault(ExtensionProblem.manifest));
    final manifest = await inspect(command);
    expect(manifest.permissions, {ExtensionPermission.createMap});
    expect(manifest.digest, hasLength(64));
    entry.writeAsStringSync('error("not reviewed")');
    await expectLater(runtime.load(folder.path, manifest), fault(ExtensionProblem.changed));
  });

  test('invalid contributions and startup errors leave no running package', () async {
    for (final source in [
      'error("startup")',
      'canvelis.default("map.new.layout", "unknown")',
      'canvelis.on("assistant.opened", error)',
      'canvelis.command{id="go", title="Go", menus={"unknown"}, run=error}',
    ]) {
      await expectLater(load(source), fault(ExtensionProblem.script));
    }
    expect((await load(command)).contributions.commands.single.id, 'go');
  });

  test('ordered controls, defaults, event calls and host replies cross the native boundary', () async {
    final instance = await load('''
      $command
      canvelis.panel{id="tools", title="Tools", controls={
        {type="text", text="Study"},
        {type="choice", label="Layout", preference="layout", initial="vertical", scope="canvas",
         options={{"vertical","Vertical"},{"horizontal","Horizontal"}}},
        {type="button", label="Create", command="go"},
        {type="selection"}
      }}
      canvelis.default("map.new.layout","vertical")
      canvelis.on("map.changed", function() canvelis.map.selection() end)
    ''');
    final offered = instance.contributions;
    expect(offered.commands.single.menus, ExtensionMenu.values.toSet());
    expect(offered.commands.single.shortcut, 'ctrl+alt+j');
    expect(offered.defaults[ExtensionDefault.newMapLayout], 'vertical');
    final controls = offered.panels.single.controls;
    expect((controls.first as ExtensionText).text, 'Study');
    final choice = controls[1] as ExtensionChoice;
    expect(choice.options.keys, ['vertical', 'horizontal']);
    expect(choice.scope, PreferenceScope.canvas);
    expect((controls[2] as ExtensionButton).command, 'go');
    expect(controls.last, isA<ExtensionSelection>());
    final request = (await instance.start(go))!;
    expect(request.operation, 'preference.get');
    expect(request.input, {'key': 'layout'});
    final create = (await instance.answer(request.id, const ExtensionReply('ready', value: 'vertical')))!;
    expect(create.operation, 'map.create');
    expect(create.version, extensionApi);
    expect(create.input, {
      'layout': 'vertical',
      'root': {
        'heading': 'Journey',
        'children': [{'heading': 'Tickets'}],
      },
    });
    expect(await instance.answer(create.id, const ExtensionReply('refused')), isNull);
    final event = await instance.start(EventCall(offered.events.single));
    expect(event?.operation, 'map.selection');
  });

  test('revocation and disable discard late answers without disturbing a new call', () async {
    const reply = ExtensionReply('ready', value: 'vertical');
    for (var i = 0; i < 5; i++) {
      final instance = await load(command);
      final old = (await instance.start(go))!;
      instance.cancel();
      final next = (await instance.start(go))!;
      await expectLater(instance.answer(old.id, reply), fault(ExtensionProblem.cancelled));
      final pending = (await instance.answer(next.id, reply))!;
      instance.close();
      instance.close();
      await expectLater(instance.answer(pending.id, reply), fault(ExtensionProblem.closed));
      await expectLater(instance.start(go), fault(ExtensionProblem.closed));
    }
  });

  test('cancelling running code lets the next command start', () async {
    final instance = await load('$command canvelis.command{id="loop",title="Loop",run=function() while true do end end}');
    final pending = instance.start(const CommandCall('loop'));
    instance.cancel();
    await expectLater(pending, fault(ExtensionProblem.cancelled));
    expect((await instance.start(go))?.operation, 'preference.get');
  });

  test('memory and time failures retire the handle', () async {
    for (final (source, problem) in [
      ('while true do end', ExtensionProblem.time),
      ('local s = string.rep("x", 1 << 30)', ExtensionProblem.memory),
    ]) {
      final instance = await load('canvelis.command{id="go",title="Go",run=function() $source end}');
      await expectLater(instance.start(go), fault(problem));
      await expectLater(instance.start(go), fault(ExtensionProblem.closed));
    }
  });
}
