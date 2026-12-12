import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/depth_gauge.dart';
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

  testWidgets('reordered quick colors and removed presets survive reopening', (tester) async {
    await open(tester, desktop, settings.copyWith(
      penSizes: [3, 5, 8, 9, 10, 11, 12, 13, 14, 15],
    ));
    expect(find.byKey(const ValueKey('add-size')), findsNothing);
    expect(find.byTooltip('Quick color White'), findsNothing);
    await dragColor(tester, 6, 5, PointerDeviceKind.mouse);
    expect(find.byTooltip('Quick color White'), findsOneWidget);
    expect(find.byTooltip('Quick color Orange'), findsNothing);

    Future<void> remove(String item) async {
      final start = tester.getCenter(find.byKey(ValueKey(item)));
      final gesture = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
      await gesture.moveBy(const Offset(0, -24));
      await tester.pump();
      final trash = find.byKey(const ValueKey('remove-preset'));
      expect(trash, findsOneWidget);
      await gesture.moveTo(tester.getCenter(trash));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(trash, findsNothing);
    }

    await remove('drag-color-0');
    await remove('drag-size-0');
    expect(find.byKey(const ValueKey('add-size')), findsOneWidget);
    expect(find.byTooltip('Quick size 10 px'), findsOneWidget);
    final reloaded = DeviceSettings.fromJson(saved.toJson());
    expect(reloaded.penPresets.colors.map((entry) => entry.$1),
      ['Blue', 'Red', 'Green', 'Purple', 'White', 'Orange']);
    expect(reloaded.penPresets.sizes, [5, 8, 9, 10, 11, 12, 13, 14, 15]);
    expect(reloaded.penColor, DrawingPresets.darkInk, reason: 'removing a preset keeps the current brush');
    expect(reloaded.highlighterPresets.sizes, DrawingPresets.highlighter.sizes);
    await tester.tap(find.byKey(const ValueKey('add-size')));
    await tester.pump();
    expect(find.byKey(const ValueKey('add-size')), findsNothing);
    expect(saved.penSizes!.last, 3);
  });

  testWidgets('the grip stays reachable and dragging does not reach the canvas', (tester) async {
    final palette = find.byKey(const ValueKey('floating-palette'));
    final grip = find.byKey(const ValueKey('floating-palette-grip'));
    for (final size in [phone, const Size(834, 1112), desktop, const Size(375, 300)]) {
      await open(tester, size, size == desktop ? settings.copyWith(
        defaultToolPosition: ToolPosition.left,
        zoomGaugePosition: ZoomGaugePosition.right,
      ) : settings);
      await tester.tap(find.byTooltip('Close presets'));
      await tester.pump();
      final revision = core.navigationRevision();
      final original = tester.getRect(palette);
      await tester.fling(grip, const Offset(-260, -320), 1800);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final moved = tester.getRect(palette);
      expect(moved.top, lessThan(original.top), reason: 'the grip moves the palette at $size');
      expect((Offset.zero & size).contains(moved.topLeft), isTrue);
      expect((Offset.zero & size).contains(moved.bottomRight), isTrue);
      expect(moved.contains(tester.getCenter(grip)), isTrue);
      if (size == desktop) {
        final gauge = tester.getRect(find.byType(DepthGauge));
        await tester.drag(grip, Offset(size.width, gauge.center.dy - moved.center.dy));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final atEdge = tester.getRect(palette);
        expect(atEdge.right, closeTo(size.width - 15, 0.1));
        expect(atEdge.overlaps(gauge), isTrue);
      }
      expect(core.canUndo(), isFalse);
      expect(core.navigationRevision(), revision);
      await tester.tap(find.byTooltip('Select'));
      await tester.pump();
      expect(palette, findsNothing);
      await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump();
      expect(find.byTooltip('Quick color Yellow'), findsOneWidget);
      await tester.tap(find.byTooltip('Hand'));
      await tester.pump();
      expect(palette, findsNothing);
    }
  });

  testWidgets('only the painted palette intercepts canvas input', (tester) async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Close presets'));
    await tester.pump();
    final palette = tester.getRect(find.byKey(const ValueKey('floating-palette')));
    await tester.tapAt(palette.center);
    await tester.pump();
    expect(core.canUndo(), isFalse);

    final corner = palette.topLeft + const Offset(3, 3);
    final stroke = await tester.startGesture(corner, kind: PointerDeviceKind.stylus);
    await tester.pump();
    await stroke.moveBy(const Offset(0, 16));
    await tester.pump();
    await stroke.up();
    await tester.pump();
    expect(core.canUndo(), isTrue);
  });

  test('new preset rows preserve empty lists and validate saved sizes', () {
    final read = DeviceSettings.fromJson({
      'paletteVersion': 2,
      'penPalette': [],
      'penSizes': [],
      'highlighterSizes': [20, 20.0, double.nan, 4, 49, 12, 32],
    });
    expect(read.penPresets.colors, isEmpty);
    expect(read.penPresets.sizes, isEmpty);
    expect(read.highlighterPresets.sizes, [20, 12, 32]);
    expect(DeviceSettings.fromJson(read.toJson()).penPresets.colors, isEmpty);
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
