import 'package:canvelis/canvas_screen/laser.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  const enabled = DeviceSettings(textOnce: true, penPopupShown: true);
  const at = Offset(300, 200);
  const outside = Offset(800, 500);
  core.Tool tool(WidgetTester tester) => tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;

  test('Text once is opt-in and survives unrelated settings changes and reload', () {
    expect(const DeviceSettings().textOnce, isFalse);
    expect(DeviceSettings.fromJson({}).textOnce, isFalse);
    expect(DeviceSettings.fromJson({'textOnce': 'true'}).textOnce, isFalse);
    final saved = enabled.copyWith(fingerToPan: true).toJson();
    expect(DeviceSettings.fromJson(saved).textOnce, isTrue);
    expect(DeviceSettings.fromJson(enabled.copyWith(textOnce: false).toJson()).textOnce, isFalse);
  });

  testWidgets('Use Text once toggles in place and applies to the next box', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    final toggle = find.byKey(const ValueKey('text-choice-once'));
    expect(find.descendant(of: toggle, matching: find.byIcon(Icons.check_box_outline_blank)), findsOneWidget);
    Focus.of(tester.element(find.text('Use Text once')), createDependency: false).requestFocus();
    await frames(tester);
    await key(tester, LogicalKeyboardKey.enter);
    expect(find.descendant(of: toggle, matching: find.byIcon(Icons.check_box)), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('text-choice-box')));
    await frames(tester);
    await press(tester, at);
    await type(tester, 'Once');
    await press(tester, outside);
    expect(tool(tester), core.Tool.draw);
    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(toggle);
    await frames(tester);
    expect(find.descendant(of: toggle, matching: find.byIcon(Icons.check_box_outline_blank)), findsOneWidget);
  });

  for (final (size, device) in [
    (const Size(375, 812), PointerDeviceKind.touch),
    (const Size(820, 1180), PointerDeviceKind.stylus),
  ]) {
    testWidgets('Text once is reachable with $device on $size', (tester) async {
      await openCanvas(tester, size: size, settings: const DeviceSettings(compact: true, penPopupShown: true));
      await tester.tap(find.byTooltip(RegExp('^Tools,')));
      await frames(tester);
      await tester.tap(find.byTooltip('Text'));
      await frames(tester);
      final toggle = find.byKey(const ValueKey('text-choice-once'));
      await press(tester, tester.getCenter(toggle), kind: device);
      expect(find.descendant(of: toggle, matching: find.byIcon(Icons.check_box)), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('text-choice-page')));
      await frames(tester);
      await tester.tap(find.byKey(const ValueKey('text-choice-continuous')));
      await frames(tester);
      await press(tester, const Offset(100, 160), kind: device);
      await type(tester, 'Notes');
      await key(tester, LogicalKeyboardKey.escape);
      expect(core.typedPage(id: core.listEmbeds().single.id)!.text, 'Notes');
      expect(find.byTooltip('Tools, Pen'), findsOneWidget);
      expect(field, findsNothing);
    });
  }

  for (final kind in ['box', 'continuous', 'a4', 'letter']) {
    testWidgets('Text once keeps editing $kind until Done and restores the pen for the next stroke', (tester) async {
      await openCanvas(tester, settings: enabled);
      await key(tester, LogicalKeyboardKey.keyT);
      if (kind != 'box') {
        await tester.tap(find.byKey(const ValueKey('text-choice-page')));
        await frames(tester);
      }
      await tester.tap(find.byKey(ValueKey('text-choice-$kind')));
      await frames(tester);
      await press(tester, at);
      await type(tester, 'First');
      expect(tool(tester), core.Tool.text);
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
      await type(tester, 'First draft');
      await key(tester, LogicalKeyboardKey.escape);
      expect(field, findsNothing);
      expect(tool(tester), core.Tool.draw);
      final id = core.listEmbeds().single.id;
      expect(kind == 'box' ? core.textEmbed(id: id)!.text : core.typedPage(id: id)!.text, 'First draft');
      final before = core.debugSessionStats().strokeCount.toInt();
      await press(tester, const Offset(90, 140), to: const Offset(210, 140));
      expect(core.debugSessionStats().strokeCount.toInt(), before + 1);
    });
  }

  for (final previous in ['Laser', 'Hand']) {
    testWidgets('Text once restores $previous and respects an explicit switch on the next box', (tester) async {
      await openCanvas(tester, settings: enabled);
      await tester.tap(find.byTooltip(previous));
      await frames(tester);
      var laserUpdates = 0;
      if (previous == 'Laser') {
        tester.widget<LaserOverlay>(find.byType(LaserOverlay)).trail.addListener(() => laserUpdates++);
      }
      await key(tester, LogicalKeyboardKey.keyT);
      await press(tester, at);
      await type(tester, 'First');
      final place = core.textPlace()!;
      final savedRevision = core.navigationRevision() + BigInt.one;
      await press(tester, outside, to: outside + const Offset(100, 0));
      expect(field, findsNothing);
      expect(laserUpdates, 0);
      final id = core.listEmbeds().single.id;
      expect(core.textPlace(id: id), place);
      expect(core.navigationRevision(), savedRevision);
      final restored = tester.widget<CanvasDock>(find.byType(CanvasDock));
      expect(restored.laserSelected, previous == 'Laser');
      expect(restored.handSelected, previous == 'Hand');
      await press(tester, const Offset(90, 140), to: const Offset(210, 140));
      if (previous == 'Laser') expect(laserUpdates, greaterThan(0));
      expect(core.navigationRevision() != savedRevision, previous == 'Hand');
      final moved = core.textPlace(id: id)!;
      expect(moved.$1, place.$1 + (previous == 'Hand' ? 120 : 0));
      expect(moved.$2, place.$2);
      expect(moved.$3, place.$3);
      expect(core.debugSessionStats().strokeCount, BigInt.zero);

      await key(tester, LogicalKeyboardKey.keyT);
      await press(tester, outside);
      await type(tester, 'Second');
      await tester.tap(find.byTooltip(previous == 'Laser' ? 'Hand' : 'Laser'));
      await frames(tester);
      expect(field, findsNothing);
      expect(core.listEmbeds(), hasLength(2));
      final selected = tester.widget<CanvasDock>(find.byType(CanvasDock));
      expect(selected.laserSelected, previous == 'Hand');
      expect(selected.handSelected, previous == 'Laser');
    });
  }

  testWidgets('empty box and existing edit leave Text ready for a new placement', (tester) async {
    await openCanvas(tester, settings: enabled);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, at);
    await key(tester, LogicalKeyboardKey.escape);
    expect(tool(tester), core.Tool.text);
    expect(core.listEmbeds(), isEmpty);
    await press(tester, at);
    await type(tester, 'One');
    await press(tester, outside);
    expect(tool(tester), core.Tool.draw);
    await tester.tap(find.byTooltip('Highlighter'));
    await frames(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(310, 200));
    await type(tester, 'Edited');
    await press(tester, outside);
    expect(tool(tester), core.Tool.text);
    await press(tester, outside);
    await type(tester, 'Two');
    await press(tester, at);
    expect(tool(tester), core.Tool.highlight);
    expect(core.listEmbeds(), hasLength(2));
  });

  testWidgets('finishing an existing page edit does not restore the previous tool', (tester) async {
    await openCanvas(tester, settings: enabled);
    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(find.byKey(const ValueKey('text-choice-page')));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('text-choice-continuous')));
    await frames(tester);
    await press(tester, at);
    await type(tester, 'Page');
    await key(tester, LogicalKeyboardKey.escape);
    final id = core.listEmbeds().single.id;
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, at + const Offset(40, 40));
    await type(tester, 'Revised');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.typedPage(id: id)!.text, 'Revised');
    expect(tool(tester), core.Tool.text);
  });

  testWidgets('a cancelled pointer leaves Text ready without opening an editor', (tester) async {
    await openCanvas(tester, settings: enabled);
    await key(tester, LogicalKeyboardKey.keyT);
    final gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await gesture.cancel();
    await frames(tester);
    expect(field, findsNothing);
    expect(tool(tester), core.Tool.text);
    expect(core.listEmbeds(), isEmpty);
  });

  for (final kind in ['continuous', 'a4', 'letter']) {
    testWidgets('cancelling a new $kind page leaves no saved page or undo action', (tester) async {
      await openCanvas(tester, settings: enabled);
      await key(tester, LogicalKeyboardKey.keyT);
      await tester.tap(find.byKey(const ValueKey('text-choice-page')));
      await frames(tester);
      await tester.tap(find.byKey(ValueKey('text-choice-$kind')));
      await frames(tester);
      final gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await gesture.moveBy(const Offset(50, 0));
      await tester.pump();
      expect(core.listEmbeds(), isEmpty);
      await gesture.cancel();
      await frames(tester);
      expect(field, findsNothing);
      expect(tool(tester), core.Tool.text);
      expect(core.listEmbeds(), isEmpty);
      expect(core.canUndo(), isFalse);
      expect(core.canRedo(), isFalse);
      await press(tester, at);
      await type(tester, 'Retry');
      await key(tester, LogicalKeyboardKey.escape);
      expect(core.typedPage(id: core.listEmbeds().single.id)!.text, 'Retry');
      expect(tool(tester), core.Tool.draw);
    });
  }

  testWidgets('switching tools before page release discards the pending placement', (tester) async {
    await openCanvas(tester, settings: enabled);
    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(find.byKey(const ValueKey('text-choice-page')));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('text-choice-continuous')));
    await frames(tester);
    final gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await key(tester, LogicalKeyboardKey.keyH);
    await gesture.up();
    await frames(tester);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isTrue);
    expect(field, findsNothing);
    expect(core.listEmbeds(), isEmpty);
    expect(core.canUndo(), isFalse);
  });

  testWidgets('explicit tool choice wins while placing text', (tester) async {
    await openCanvas(tester, settings: enabled);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, at);
    await type(tester, 'One');
    await tester.tap(find.byTooltip('Highlighter'));
    await frames(tester);
    expect(field, findsNothing);
    expect(tool(tester), core.Tool.highlight);
  });

  testWidgets('default allows consecutive placements after clicking away', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    for (final point in [at, outside]) {
      await press(tester, point);
      await type(tester, 'One');
      await press(tester, const Offset(600, 400));
      expect(tool(tester), core.Tool.text);
    }
    expect(core.listEmbeds(), hasLength(2));
  });
}
