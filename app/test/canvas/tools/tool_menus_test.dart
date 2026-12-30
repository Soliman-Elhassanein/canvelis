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

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await frames(tester);
  }

  core.Tool tool(WidgetTester tester) => tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;

  testWidgets('Only opening Page in More reveals page sizes, even with mouse hover', (tester) async {
    await openCanvas(tester);
    await tap(tester, find.byKey(const ValueKey('dock-more-options')));
    final page = find.text('Page');
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(page));
    await frames(tester);
    for (final label in ['Continuous', 'A4', 'Letter']) {
      expect(find.text(label), findsNothing);
    }
    await tap(tester, page);
    for (final label in ['Continuous', 'A4', 'Letter']) {
      expect(find.text(label), findsOneWidget);
    }
    await key(tester, LogicalKeyboardKey.escape);
    await tap(tester, find.byKey(const ValueKey('dock-more-options')));
    expect(find.text('Continuous'), findsNothing);
    await key(tester, LogicalKeyboardKey.keyT);
    for (final label in ['Page', 'Continuous', 'A4', 'Letter', 'Open .md', 'Auto unselect']) {
      expect(find.text(label), findsNothing);
    }
    await tap(tester, find.byTooltip('Text settings'));
    expect(find.text('Auto unselect'), findsOneWidget);
  });

  testWidgets('Opening Text after choosing a page resets placement to a box', (tester) async {
    await openCanvas(tester);
    await openPageMenu(tester);
    await tap(tester, find.text('Letter'));
    await key(tester, LogicalKeyboardKey.keyT);
    expect(find.text('Page'), findsNothing);
    await press(tester, const Offset(300, 200));
    await type(tester, 'Box');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds().single.kind, core.EmbedKind.text);
  });

  testWidgets('Text stays active after Done with Auto unselect off', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    for (final point in [const Offset(300, 200), const Offset(800, 500)]) {
      await press(tester, point);
      await type(tester, 'New box');
      await key(tester, LogicalKeyboardKey.escape);
      expect(field, findsNothing);
      expect(tool(tester), core.Tool.text);
    }
    expect(core.listEmbeds(), hasLength(2));
  });

  testWidgets('Cancelling Erase part leaves it ready for the next gesture', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(eraserOnce: true, penPopupShown: true));
    await tap(tester, find.byTooltip('Eraser'));
    const point = Offset(300, 200);
    final gesture = await tester.startGesture(point, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await gesture.cancel();
    await frames(tester);
    expect(tool(tester), core.Tool.erasePart);
    await press(tester, point, to: const Offset(400, 200));
    expect(tool(tester), core.Tool.draw);
  });

  for (final (action, textOnce, eraserOnce, expected) in [
    ('toggle', true, true, 'Highlighter'),
    ('erase', true, true, 'Highlighter'),
    ('choose Text', true, true, 'Eraser'),
    ('toggle', false, true, 'Text'),
    ('erase', true, false, 'Highlighter'),
  ]) {
    testWidgets('Compact Eraser $action with Text once $textOnce and Eraser once $eraserOnce', (tester) async {
      await openCanvas(tester, size: const Size(375, 812), settings: DeviceSettings(
        compact: true, eraserOnce: eraserOnce, textOnce: textOnce, penPopupShown: true,
      ));
      Future<void> choose(String name) async {
        await tap(tester, find.byTooltip(RegExp('^Tools,')));
        await tap(tester, find.byTooltip(name));
        if (name == 'Text') await key(tester, LogicalKeyboardKey.escape);
      }

      await choose('Highlighter');
      await choose('Text');
      final eraser = find.byTooltip('Eraser');
      await tap(tester, eraser);
      expect(find.byTooltip('Tools, Eraser'), findsOneWidget);
      if (action == 'choose Text') {
        await choose('Text');
      } else {
        if (action == 'erase') {
          await press(tester, const Offset(80, 350), to: const Offset(200, 350));
          expect(find.byTooltip(eraserOnce ? 'Tools, Text' : 'Tools, Eraser'), findsOneWidget);
        }
        if (action == 'toggle' || !eraserOnce) await tap(tester, eraser);
      }
      expect(find.byTooltip('Tools, Text'), findsOneWidget);
      await press(tester, const Offset(100, 200));
      await type(tester, 'Compact');
      await key(tester, LogicalKeyboardKey.escape);
      expect(core.textEmbed(id: core.listEmbeds().single.id)!.text, 'Compact');
      expect(find.byTooltip('Tools, $expected'), findsOneWidget);
    });
  }

  for (final interrupted in [core.Tool.eraseStroke, core.Tool.text]) {
    testWidgets('Quick Select preserves the Auto unselect return tool for $interrupted', (tester) async {
      await openCanvas(tester, settings: const DeviceSettings(
        eraserMode: EraserMode.stroke, eraserOnce: true, textOnce: true, penPopupShown: true,
      ));
      const point = Offset(300, 200);
      if (interrupted == core.Tool.eraseStroke) {
        await press(tester, const Offset(200, 200), to: const Offset(400, 200));
        expect(core.debugSessionStats().strokeCount.toInt(), 1);
      }
      await tap(tester, find.byTooltip('Highlighter'));
      if (interrupted == core.Tool.text) {
        await key(tester, LogicalKeyboardKey.keyT);
      } else {
        await tap(tester, find.byTooltip('Eraser'));
      }
      expect(tool(tester), interrupted);
      final right = await tester.startGesture(const Offset(900, 300),
          kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(tool(tester), core.Tool.select);
      await right.up();
      await frames(tester);
      expect(core.selectionCount(), 0);
      expect(tool(tester), interrupted);
      if (interrupted == core.Tool.text) {
        await press(tester, point);
        await type(tester, 'After Quick Select');
        expect(tool(tester), core.Tool.text);
        await key(tester, LogicalKeyboardKey.escape);
        expect(core.textEmbed(id: core.listEmbeds().single.id)!.text, 'After Quick Select');
      } else {
        await press(tester, const Offset(300, 150), to: const Offset(300, 250));
        expect(core.debugSessionStats().strokeCount.toInt(), 0);
      }
      expect(tool(tester), core.Tool.highlight);
    });
  }

  for (final previous in ['Hand', 'Laser']) {
    testWidgets('Auto unselect returns to $previous after an erase gesture', (tester) async {
      await openCanvas(tester, settings: const DeviceSettings(eraserOnce: true, penPopupShown: true));
      await tap(tester, find.byTooltip(previous));
      await tap(tester, find.byTooltip('Eraser'));
      await press(tester, const Offset(300, 200), to: const Offset(400, 200));
      final dock = tester.widget<CanvasDock>(find.byType(CanvasDock));
      expect(dock.handSelected, previous == 'Hand');
      expect(dock.laserSelected, previous == 'Laser');
    });
  }

  for (final enabled in [false, true]) {
    testWidgets('Eraser Auto unselect $enabled takes effect only on release after changing mode', (tester) async {
      await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
      await press(tester, const Offset(200, 200), to: const Offset(400, 200));
      await tap(tester, find.byTooltip('Highlighter'));
      await tap(tester, find.byTooltip('Eraser'));
      await tap(tester, find.byTooltip('Eraser'));
      expect(find.text('Auto unselect'), findsNothing);
      if (enabled) {
        await tap(tester, find.byTooltip('Eraser settings'));
        await tap(tester, find.text('Auto unselect'));
        await tap(tester, find.byTooltip('Eraser settings'));
      }
      await tap(tester, find.text('Erase stroke'));
      final gesture = await tester.startGesture(const Offset(300, 150), kind: PointerDeviceKind.mouse);
      await gesture.moveTo(const Offset(300, 200));
      await tester.pump();
      expect(tool(tester), core.Tool.eraseStroke);
      await gesture.up();
      await frames(tester);
      expect(core.debugSessionStats().strokeCount.toInt(), 0);
      expect(tool(tester), enabled ? core.Tool.highlight : core.Tool.eraseStroke);
    });
  }
}
