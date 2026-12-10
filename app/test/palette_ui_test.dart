import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/ink_ring.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late DeviceSettings saved;
  const desktop = Size(1440, 900);
  const phone = Size(375, 740);
  const settings = DeviceSettings(penPopupShown: true, seenHints: {'inkRing', 'pinchExit'});

  Future<void> open(WidgetTester tester, Size size, DeviceSettings start) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    saved = start;
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false,
      settings: start,
      onUpdateSettings: (next) async => saved = next,
    )));
    await tester.pump();
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsOneWidget);
  }

  List<String> row(WidgetTester tester) => [
    for (final (name, _) in tester.widget<DrawingStylePopover>(find.byType(DrawingStylePopover)).presets.colors) name,
  ];

  testWidgets('+ opens the picker; Add puts the color at the end of the row, draws with it and saves it',
    (tester) async {
    for (final size in [phone, desktop]) {
      await open(tester, size, settings);
      expect(find.byKey(const ValueKey('color-picker')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('add-color')));
      await tester.pump();
      expect(find.byKey(const ValueKey('color-picker')), findsOneWidget, reason: '$size');
      expect(tester.takeException(), isNull, reason: 'the picker fits at $size');
      await tester.enterText(find.byKey(const ValueKey('color-picker-hex')), '#3d9ccc');
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('color-picker-add')));
      await tester.tap(find.byKey(const ValueKey('color-picker-add')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('color-picker')), findsNothing);
      expect(row(tester).last, 'Custom #3D9CCC');
      expect(saved.penColor, 0xFF3D9CCC);
      expect(saved.penPalette!.last, 0xFF3D9CCC);

      await tester.pumpWidget(const SizedBox.shrink());
      await open(tester, size, DeviceSettings.fromJson(saved.toJson()));
      expect(row(tester).last, 'Custom #3D9CCC', reason: 'the added color survives a restart');
      expect(saved.penColor, 0xFF3D9CCC);
    }
  });

  testWidgets('Cancel closes the picker without adding', (tester) async {
    await open(tester, desktop, settings);
    final before = row(tester);
    await tester.tap(find.byKey(const ValueKey('add-color')));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(find.byKey(const ValueKey('color-picker')), findsNothing);
    expect(row(tester), before);
  });

  Future<void> dragColor(WidgetTester tester, int from, int to, PointerDeviceKind kind) async {
    final start = tester.getCenter(find.byKey(ValueKey('drag-color-$from')));
    final end = tester.getCenter(find.byKey(ValueKey('drag-color-$to')));
    final gesture = await tester.startGesture(start, kind: kind);
    if (kind == PointerDeviceKind.touch) await tester.pump(const Duration(milliseconds: 350));
    for (var i = 1; i <= 8; i++) {
      await gesture.moveTo(Offset.lerp(start, end, i / 8)!);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('dragging a color moves it with a mouse at once and on touch after a hold; the pen color stays',
    (tester) async {
    await open(tester, desktop, settings);
    expect(row(tester).take(3), ['Dark ink', 'Blue', 'Red']);
    await dragColor(tester, 0, 2, PointerDeviceKind.mouse);
    expect(row(tester).take(3), ['Blue', 'Red', 'Dark ink']);
    expect(saved.penColor, DrawingPresets.darkInk, reason: 'moving a color does not change the pen color');

    await dragColor(tester, 2, 0, PointerDeviceKind.touch);
    expect(row(tester).take(3), ['Dark ink', 'Blue', 'Red']);

    final quick = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('drag-color-1'))),
      kind: PointerDeviceKind.touch);
    await quick.moveBy(const Offset(120, 0));
    await quick.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(row(tester).take(3), ['Dark ink', 'Blue', 'Red'], reason: 'a quick touch swipe does not move colors');

    await tester.tap(find.byTooltip('Red'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.penColor, 0xFFD93025, reason: 'a tap still picks the color');
  });

  test('a saved row drops bad and repeated entries and never loses a built-in color', () {
    final read = DeviceSettings.fromJson({
      'penPalette': [0xFFD93025, 'blue', 0xFFD93025, 0x003D9CCC, 0xFF3D9CCC],
      'penColor': 0xFF3D9CCC,
    });
    final names = [for (final (name, _) in read.penPresets.colors) name];
    expect(names.first, 'Red');
    expect(names[1], 'Custom #3D9CCC');
    expect(names.toSet(), {for (final (name, _) in DrawingPresets.pen.colors) name}..add('Custom #3D9CCC'));
    expect(names.length, DrawingPresets.pen.colors.length + 1);
    expect(read.penColor, 0xFF3D9CCC);
    expect(DeviceSettings.fromJson({'penColor': 0xFF3D9CCC}).penColor, DrawingPresets.pen.defaultColor,
      reason: 'a custom color with no saved row falls back');
  });

  testWidgets('the ink ring shows the first colors of the row, in row order, without crowding', (tester) async {
    final many = [
      for (final (_, value) in DrawingPresets.pen.colors) value,
      for (var i = 1; i <= 6; i++) 0xFF100000 * i + 0x40,
    ];
    final presets = DrawingPresets.pen.withPalette(many);
    tester.view.physicalSize = desktop;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Stack(children: [InkRing(
      center: const Offset(400, 400),
      presets: presets,
      color: many.first,
      width: 3,
      onColor: (_) {},
      onWidth: (_) {},
      onClose: () {},
    )])));
    final shown = [for (final (name, _) in presets.colors) if (find.byKey(ValueKey('ink-ring-color-$name')).evaluate().isNotEmpty) name];
    expect(shown, [for (final (name, _) in presets.colors.take(InkRing.maxColors)) name]);
    final rects = [for (final name in shown) tester.getRect(find.byKey(ValueKey('ink-ring-color-$name')))];
    for (var i = 0; i < rects.length; i++) {
      for (var j = i + 1; j < rects.length; j++) {
        expect((rects[i].center - rects[j].center).distance, greaterThan(rects[i].width + 8),
          reason: 'tap areas of ${shown[i]} and ${shown[j]} must not overlap');
      }
    }
  });
}
