import 'dart:io';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/runtime/runtime.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('a Lua command builds numbered practice sessions with only map.create', () async {
    core.newCanvas();
    final engine = RustEngine();
    BigInt revision() => engine.frame(1440, 900, 0).assistantRevision!;
    revision();
    var covered = true;
    final maps = MapRegistry(engine, CanvasController(engine),
        shown: revision, platform: MapPlatform.linux, changed: (_) {},
        room: () => (area: (0, 0, 1440, 900), panels: [if (covered) (0, 0, 1440, 900)]));
    addTearDown(maps.close);
    final canvas = FakeCanvas(maps);
    final host = ExtensionHost(runtime: platformExtensionRuntime()!, store: MemoryExtensionStore())..attach(canvas);
    addTearDown(host.dispose);
    final package = await host.add(Directory('test/fixtures/map_author').absolute.path);
    expect(package.requested, {ExtensionPermission.createMap});
    host.decidePermissions(package, package.requested, allow: false);
    await host.enable(package);
    expect(package.phase, ExtensionPhase.on, reason: package.problem);
    final command = package.commands.single;
    expect(command.id, 'practice');
    expect(command.menus, {ExtensionMenu.more});
    final action = package.panels.single.controls.whereType<ExtensionButton>().single;
    expect(action.command, command.id);

    await host.run(package, action.command);
    expect(canvas.notices.single, 'Practice Planner: Allow map creation in Settings to plan practice sessions.');
    host.decidePermissions(package, package.requested, allow: true);
    await host.run(package, action.command);
    expect(canvas.notices.last, 'Practice Planner: Close a panel to make room for the practice plan.');
    expect(canvas.shown, isEmpty);
    expect(core.listEmbeds(), isEmpty);

    covered = false;
    int? embedsBeforeApproval;
    canvas.decide = (_) async {
      embedsBeforeApproval = core.listEmbeds().length;
      return true;
    };
    await host.run(package, action.command);
    expect(embedsBeforeApproval, 0);
    expect(package.problem, isNull);
    expect(package.phase, ExtensionPhase.on);
    expect(canvas.notices, hasLength(2));
    expect(canvas.shown, hasLength(1));
    final map = core.mindMap(id: core.listEmbeds().single.id, revision: revision())!;
    expect(map.layout, core.MapLayout.horizontal);
    final topics = {for (final topic in map.topics) topic.id: topic};
    final root = topics[map.root]!;
    expect(root.heading, 'Practice');
    expect(root.children, hasLength(3));
    expect(topics, hasLength(10));
    for (var day = 1; day <= 3; day++) {
      final session = topics[root.children[day - 1]]!;
      expect(session.heading, 'Day $day');
      expect(session.children.map((id) => topics[id]!.heading), ['Warm up', 'Exercise $day']);
    }
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });
}
