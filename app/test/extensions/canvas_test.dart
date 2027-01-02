import 'package:canvelis/canvas_screen/canvas_screen.dart';
import 'package:canvelis/embeds/native_map_preview.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';
import '../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('canvas binds the command, keeps its map editable and drops a revoked panel', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    final runtime = FakeRuntime({'/study': FakePackage(
      contributions: const ExtensionContributions(
        commands: [ExtensionCommand(id: 'go', title: 'Create Journey', shortcut: 'f9', menus: {ExtensionMenu.more})],
        panels: [ExtensionPanel(id: 'journey', title: 'Study Tools', controls: [
          ExtensionSelection(), ExtensionButton(label: 'Create', command: 'go'),
        ])],
      ),
      commands: {'go': (ask) => ask('map.create', {'root': {'heading': 'Journey'}})},
    )});
    final host = ExtensionHost(runtime: runtime, store: MemoryExtensionStore());
    addTearDown(host.dispose);
    final package = await host.add('/study');
    host.decidePermissions(package, package.undecided, allow: true);
    await host.enable(package);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: CanvasScreen(
      inkLayer: false, canvasIdHex: 'aa', extensions: host,
      settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
    )));
    await settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.f9);
    await settle(tester);
    expect(find.byType(NativeMapPreview), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(core.listEmbeds(), isEmpty);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await settle(tester);
    final panel = find.text('Study Tools');
    await tester.ensureVisible(panel);
    await tester.pump();
    await tester.tap(panel);
    await settle(tester);
    await tester.tap(find.text('Create'));
    await settle(tester);
    await tester.tap(find.text('Apply'));
    await settle(tester);
    expect(runtime.instances.single.replies.last.status, 'applied');
    host.remove(package);
    await settle(tester);
    expect(panel, findsNothing);
    expect(core.listEmbeds(), hasLength(1));
    await tester.tap(find.byTooltip('Add child'));
    await settle(tester);
    expect(find.byKey(const ValueKey('map-editor')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
