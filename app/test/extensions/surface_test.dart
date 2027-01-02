import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/kit/buttons.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/native_map_preview.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/surface.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';
import '../support/pills.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('the first visible revision is a baseline, only a later edit fires map.changed', (tester) async {
    core.newCanvas();
    final engine = RustEngine();
    final maps = MapRegistry(engine, CanvasController(engine), platform: MapPlatform.linux,
        shown: () => engine.frame(1280, 800, 0).assistantRevision, changed: (_) {});
    addTearDown(maps.close);
    final id = maps.session.start(engine.frame(1280, 800, 0).assistantRevision!)!;
    final runtime = FakeRuntime({'/study': FakePackage(
      permissions: {ExtensionPermission.readMap},
      contributions: const ExtensionContributions(events: {ExtensionEvent.mapChanged}),
    )});
    final host = ExtensionHost(runtime: runtime, store: MemoryExtensionStore());
    addTearDown(host.dispose);
    final package = await host.add('/study');
    host.decidePermissions(package, package.undecided, allow: true);
    await host.enable(package);
    final surface = ExtensionSurface(
      host: host, id: 'aa', context: () => throw StateError('unexpected dialog'), refresh: () {},
      maps: () => maps, selection: () => (map: id, topic: 1), ready: () => true, notice: fail,
    );
    addTearDown(surface.close);
    surface.follow({});
    surface.follow({id: BigInt.one});
    await tester.pump();
    expect(runtime.instances.single.calls, isEmpty);
    surface.follow({id: BigInt.two});
    await tester.pump();
    expect(runtime.instances.single.calls, ['map.changed']);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
      testWidgets('PDF, menu, panel and shortcut share native approval at $width in ${theme.brightness}', (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 760));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        core.newCanvas();
        final engine = RustEngine();
        BigInt revision() => engine.frame(width, 760, 0).assistantRevision!;
        revision();
        final maps = MapRegistry(engine, CanvasController(engine),
            shown: revision, platform: MapPlatform.linux, changed: (_) {});
        addTearDown(maps.close);
        final runtime = FakeRuntime({'/study': FakePackage(
          contributions: const ExtensionContributions(
            commands: [ExtensionCommand(id: 'go', title: 'Journey', shortcut: 'f9',
                menus: {ExtensionMenu.more, ExtensionMenu.pdf})],
            panels: [ExtensionPanel(id: 'panel', title: 'Study Tools',
                controls: [ExtensionButton(label: 'Create', command: 'go')])],
          ),
          commands: {'go': (ask) => ask('map.create', {'root': {'heading': 'Journey'}})},
        )});
        final host = ExtensionHost(runtime: runtime, store: MemoryExtensionStore());
        addTearDown(host.dispose);
        final package = await host.add('/study');
        host.decidePermissions(package, package.undecided, allow: true);
        await host.enable(package);
        late StateSetter redraw;
        late BuildContext screen;
        final surface = ExtensionSurface(
          host: host, id: 'aa', context: () => screen, refresh: () => redraw(() {}),
          maps: () => maps, selection: () => null, ready: () => true, notice: fail,
        );
        addTearDown(surface.close);
        await tester.pumpWidget(MaterialApp(theme: theme, home: Scaffold(
          body: StatefulBuilder(builder: (context, set) {
            screen = context;
            redraw = set;
            return PdfMenuActions(actions: surface.actions(ExtensionMenu.pdf), child: Stack(children: [
              EmbedPill(
                id: 1, title: EmbedTitle(name: 'Notes', onRename: (_) {}), kind: core.EmbedKind.pdf,
                rect: const Rect.fromLTWH(60, 200, 180, 20), area: Rect.fromLTWH(0, 0, width, 720),
                open: true, toggle: () {}, drag: (child) => child, pin: null,
                actions: (_) => [(Icons.content_copy, 'Copy', () {})],
              ),
              ?surface.panel(0),
            ]));
          }),
        )));
        await openSettings(tester, 1);
        await tester.tap(find.text('Journey · Study Tools'));
        await tester.pumpAndSettle();
        expect(find.byType(NativeMapPreview), findsOneWidget);
        expect(core.listEmbeds(), isEmpty);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(core.listEmbeds(), isEmpty);
        expect(runtime.instances.single.replies.single.status, 'cancelled');
        final actions = surface.actions(ExtensionMenu.more);
        actions.last.run();
        await tester.pumpAndSettle();
        final oldButton = tester.widget<KitAction>(find.widgetWithText(KitAction, 'Create')).press!;
        await tester.tap(find.text('Create'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Apply'));
        await tester.pumpAndSettle();
        expect(core.listEmbeds(), hasLength(1));
        final shortcut = surface.shortcuts(const {}).values.single;
        shortcut();
        await tester.pumpAndSettle();
        expect(find.byType(NativeMapPreview), findsOneWidget);
        host.disable(package);
        await tester.pumpAndSettle();
        expect(find.byType(NativeMapPreview), findsNothing);
        expect(find.text('Create'), findsNothing);
        shortcut();
        actions.first.run();
        await tester.pumpAndSettle();
        expect(runtime.instances.single.calls, ['go', 'go', 'go']);
        await host.enable(package);
        oldButton();
        await tester.pumpAndSettle();
        expect(runtime.instances.last.calls, isEmpty);
        expect(core.listEmbeds(), hasLength(1));
        expect(tester.takeException(), isNull);
      });
    }
  }
}
