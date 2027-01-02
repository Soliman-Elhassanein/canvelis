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

  test('Study Tools creates a native Journey that remains editable after removal', () async {
    final runtime = platformExtensionRuntime();
    if (runtime == null) {
      expect(Platform.isLinux, isFalse);
      return;
    }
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
    final host = ExtensionHost(runtime: runtime, store: MemoryExtensionStore())..attach(canvas);
    addTearDown(host.dispose);
    final package = await host.add('${Directory.current.parent.path}/examples/study-tools');
    expect(package.id, studyId);
    expect(package.undecided, {ExtensionPermission.createMap});
    host.decidePermissions(package, package.undecided, allow: true);
    await host.enable(package);
    expect(package.phase, ExtensionPhase.on, reason: package.problem);
    final command = package.commands.single;
    expect(command.menus, {ExtensionMenu.more, ExtensionMenu.pdf});
    expect(host.shortcuts(const {}), hasLength(1));
    await host.run(package, command.id);
    expect(canvas.shown, isEmpty);
    expect(core.listEmbeds(), isEmpty);
    expect(canvas.notices, ['Study Tools: No room for Journey. Close a panel or make the window larger and try again.']);
    covered = false;
    final controls = package.panels.single.controls;
    expect(controls.whereType<ExtensionButton>().single.command, command.id);
    host.choose(package, controls.whereType<ExtensionChoice>().single, 'vertical');
    await host.run(package, command.id);
    expect(canvas.shown, hasLength(1), reason: package.problem);
    host.remove(package);
    final id = core.listEmbeds().single.id;
    core.MindMapOut map() => core.mindMap(id: id, revision: revision())!;
    expect(map().layout, core.MapLayout.vertical);
    expect(map().topics.map((topic) => topic.heading),
        unorderedEquals(['Journey', 'Travel', 'Tickets', 'Route', 'Stay', 'Hotel', 'Meals']));
    final turn = engine.beginMindMapEdit(id, revision())!;
    expect(maps.session.write(() => engine.editMindMap(turn, [
      const core.MapEditIn(kind: core.MapEditKind.insert, parent: 1, index: 1, side: core.BranchSide.left),
    ], const [])), isNotNull);
    expect(map().topics, hasLength(8));
    core.undo();
    expect(map().topics, hasLength(7));
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });
}
