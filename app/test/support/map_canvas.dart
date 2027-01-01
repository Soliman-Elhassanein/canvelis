import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pump.dart';

final mapEditor = find.byKey(const ValueKey('map-editor'));
final mapTopic = find.byKey(const ValueKey('map-topic'));

core.MindMapOut shownMap(Size size) {
  final frame = RustEngine().frame(size.width, size.height, 0);
  return core.mindMap(id: core.listEmbeds().single.id, revision: frame.assistantRevision!)!;
}

Future<void> doubleTapAt(WidgetTester tester, Offset at, {PointerDeviceKind kind = PointerDeviceKind.touch}) async {
  await tester.tapAt(at, kind: kind);
  await tester.pump(const Duration(milliseconds: 40));
  await tester.tapAt(at, kind: kind);
  await settle(tester);
}

Future<void> openTopicMenu(WidgetTester tester) async {
  if (mapEditor.evaluate().isNotEmpty) {
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
  } else {
    await tester.tapAt(tester.getCenter(mapTopic), buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
  }
  await settle(tester);
}

Future<void> chooseTopicAction(WidgetTester tester, String label) async {
  await openTopicMenu(tester);
  final action = find.text(label);
  await tester.ensureVisible(action);
  await tester.pump();
  await tester.tap(action);
  await settle(tester);
}

Future<void> blankMap(
  WidgetTester tester,
  Size size, {
  bool paged = false,
  bool ask = false,
  bool armed = false,
  bool openAssistant = false,
  Autosave? autosave,
  VoidCallback? onBack,
  DeviceSettings? settings,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  if (paged) {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    core.addPage(afterActive: true);
  } else {
    core.loadScene(seed: BigInt.zero, strokes: 0);
  }
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
  await tester.pumpWidget(
    MaterialApp(
      home: CanvasScreen(
        inkLayer: false,
        autosave: autosave,
        onBack: onBack,
        settings: settings ?? const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
      ),
    ),
  );
  await settle(tester);
  if (openAssistant) {
    await tester.tap(find.byTooltip('Assistant'));
    await settle(tester);
    expect(find.byKey(const ValueKey('assistant-draft')), findsOneWidget);
  }
  await addMap(tester, size, ask: ask, armed: armed, openAssistant: openAssistant);
}

Future<void> addMap(
  WidgetTester tester,
  Size size, {
  bool ask = false,
  bool armed = false,
  bool openAssistant = false,
}) async {
  await tester.tap(find.byKey(const ValueKey('dock-more-options')));
  await tester.pumpAndSettle();
  if (openAssistant) expect(find.text('Add mind map').hitTestable(), findsOneWidget);
  await tester.tap(find.text('Add mind map'));
  await tester.pump();
  if (ask) {
    final choice = find.byKey(const ValueKey('map-ask'));
    await tester.ensureVisible(choice);
    await tester.pump();
    await tester.tap(choice);
    await settle(tester);
    return;
  }
  final start = find.text('Start with a blank map');
  await tester.ensureVisible(start);
  await tester.pump();
  await tester.tap(start);
  await settle(tester);
  if (armed) return;
  await tester.tapAt(size.center(Offset.zero));
  await settle(tester);
  expect(tester.widget<TextField>(mapEditor).focusNode!.hasFocus, isTrue);
  expect(core.listEmbeds().where((e) => e.kind == core.EmbedKind.mindMap), hasLength(1));
}

Future<void> armMap(WidgetTester tester, Size size) => blankMap(tester, size, armed: true);

Rect shownCard(Size size) =>
    RustEngine().frame(size.width, size.height, 0).pinned.singleWhere((card) => card.mindMap).pictureRect;
