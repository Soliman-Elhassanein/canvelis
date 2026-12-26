import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_bar.dart';
import 'package:canvelis/embeds/floating_layer.dart';
import 'package:canvelis/embeds/minimized_button.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/screens/floating_palette.dart';
import 'package:canvelis/screens/minimap.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/pump.dart';

const settings = DeviceSettings(
  penPopupShown: true,
  defaultToolPosition: ToolPosition.left,
  seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
);
const desktop = Size(1440, 900);

Future<void> onLinux(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

Future<void> openCanvas(WidgetTester tester, {Size size = desktop, DeviceSettings deviceSettings = settings, double uiScale = 1}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const SizedBox.shrink());
  core.loadScene(seed: BigInt.zero, strokes: 0);
  await tester.pumpWidget(MaterialApp(
    theme: CanvelisTheme.light(),
    builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!),
    home: CanvasScreen(inkLayer: false, settings: deviceSettings, onUpdateSettings: (next) async => next),
  ));
  await tester.pump();
}

Future<int> addImage(WidgetTester tester, {double zoom = 3, Offset? at}) async {
  final png = await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes());
  final ticket = core.beginAddImages(at: at == null ? null : (at.dx, at.dy));
  final intake = await tester.runAsync(() => core.intakeBytes(bytes: png!, budgetLeft: core.addBudget(ticket: ticket)));
  final id = core.addImages(ticket: ticket, items: [intake!.item!]).added.single;
  if (zoom != 1) {
    final c = tester.getSize(find.byType(CanvasScreen)).center(Offset.zero);
    core.zoomAt(x: c.dx, y: c.dy, factor: zoom);
  }
  coreChanged(tester);
  await tester.pump();
  return id;
}

Future<int> floatImage(WidgetTester tester, {double zoom = 3, Offset? at}) async {
  final id = await addImage(tester, zoom: zoom, at: at);
  core.selectEmbeds(ids: [id]);
  coreChanged(tester);
  await tester.pump();
  await tester.tap(find.byTooltip('Float on screen'));
  await tester.pump();
  return id;
}

Rect pictureRect(WidgetTester tester, int id) => tester.getRect(find.byKey(ValueKey('floating-picture-$id')));
Rect gripRect(WidgetTester tester, int id) => tester.getRect(find.byKey(ValueKey('floating-grip-$id')));
List<int> floatingOrder() =>
    [for (final e in core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero).floatingEmbeds) e.id];

Future<int> strokesIn(WidgetTester tester, Rect area) async {
  core.setTool(tool: core.Tool.select);
  core.setSelectMode(mode: core.SelectMode.rectangle);
  for (final (i, p) in [area.topLeft, area.center, area.bottomRight].indexed) {
    if (i == 0) core.pointerDown(id: BigInt.from(900), x: p.dx, y: p.dy, tUs: BigInt.zero);
    if (i > 0) core.pointerMove(id: BigInt.from(900), x: p.dx, y: p.dy, tUs: BigInt.from(i * 4000));
  }
  core.pointerUp(id: BigInt.from(900), tUs: BigInt.from(20000));
  final count = core.selectionCount();
  core.clearSelection();
  return count;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  group('fit', () {
    const area = Rect.fromLTRB(80, 70, 1432, 892);

    test('a rectangle that fits is shown as chosen', () {
      const chosen = Rect.fromLTWH(300, 300, 200, 150);
      expect(fitFloating(chosen, area, phone: false, kind: core.EmbedKind.image, pageWidth: 340).rect, chosen);
    });

    test('it stays inside the area with room for the grip, by the smallest move', () {
      for (final chosen in const [
        Rect.fromLTWH(-500, 200, 200, 150),
        Rect.fromLTWH(1400, 880, 200, 150),
        Rect.fromLTWH(600, 10, 200, 150),
      ]) {
        final fit = fitFloating(chosen, area, phone: false, kind: core.EmbedKind.image, pageWidth: 340);
        final rect = fit.rect;
        final top = area.top + floatingGripHeight + fit.strip!.height;
        expect(rect.size, chosen.size);
        expect(rect.left, greaterThanOrEqualTo(area.left));
        expect(rect.right, lessThanOrEqualTo(area.right));
        expect(fit.card.top - floatingGripHeight, greaterThanOrEqualTo(area.top));
        expect(rect.bottom, lessThanOrEqualTo(area.bottom));
        final dx = (chosen.left - rect.left).abs(), dy = (chosen.top - rect.top).abs();
        final need = Offset(
          math.max(0, math.max(area.left - chosen.left, chosen.right - area.right)),
          math.max(0, math.max(top - chosen.top, chosen.bottom - area.bottom)),
        );
        expect((dx, dy), (need.dx, need.dy));
      }
    });

    test('at least 96 px on its longer side, shape kept', () {
      final rect = fitFloating(const Rect.fromLTWH(400, 400, 64, 48), area, phone: false, kind: core.EmbedKind.image, pageWidth: 340).rect;
      expect(rect.longestSide, floatingMinSide);
      expect(rect.width / rect.height, closeTo(64 / 48, 1e-9));
      expect(rect.center, const Offset(432, 424));
    });

    test('at most half the area on a phone and 80% on a tablet or desktop, shrunk the least', () {
      const phoneArea = Rect.fromLTRB(16, 70, 367, 668);
      for (final (space, phone, cap) in [(phoneArea, true, 0.5), (area, false, 0.8)]) {
        final fit = fitFloating(Rect.fromLTWH(space.left, space.top + 30, 4000, 3000), space, phone: phone, kind: core.EmbedKind.image, pageWidth: 340);
        final rect = fit.rect;
        final share = rect.width * rect.height / (space.width * space.height);
        expect(share, lessThanOrEqualTo(cap + 1e-9));
        expect(rect.width / rect.height, closeTo(4 / 3, 1e-9));
        final roomy = rect.width >= space.width - 1e-6 || fit.card.height >= space.height - floatingGripHeight - 1e-6;
        expect(share > cap - 1e-6 || roomy, isTrue, reason: 'shrunk no more than the cap or the room needs');
      }
    });

    test('a PDF window keeps its own width and height inside the screen', () {
      const chosen = Rect.fromLTWH(300, 200, 900, 300);
      expect(fitFloating(chosen, area, phone: false, kind: core.EmbedKind.web, pageWidth: chosen.width).rect, chosen);
      expect(fitFloating(chosen, area, phone: true, kind: core.EmbedKind.web, pageWidth: chosen.width).rect, chosen);
      final big = fitFloating(const Rect.fromLTWH(-50, -50, 5000, 5000), area, phone: false, kind: core.EmbedKind.web, pageWidth: 5000).rect;
      expect(big, Rect.fromLTRB(area.left, area.top + floatingGripHeight, area.right, area.bottom));
      expect(fitFloating(const Rect.fromLTWH(300, 300, 10, 10), area, phone: false, kind: core.EmbedKind.web, pageWidth: 10).rect.size, embedWindowMin);
    });

    test('a scaled window keeps its scale on a smaller screen until its least page no longer fits, and never goes off screen', () {
      const full = Rect.fromLTWH(200, 150, 560, 620);
      for (final zoom in const [.2, .3, .6, .95, 1.5, 2.5]) {
        final chosen = full.topLeft & full.size * zoom;
        final wide = fitFloating(chosen, const Rect.fromLTWH(0, 0, 4000, 4000), phone: false, kind: core.EmbedKind.web, pageWidth: 560);
        expect((wide.rect, wide.width), (chosen, 560));
        for (final space in const [Rect.fromLTWH(8, 60, 359, 600), Rect.fromLTWH(8, 60, 284, 480), Rect.fromLTWH(8, 60, 650, 260)]) {
          final fit = fitFloating(chosen, space, phone: true, kind: core.EmbedKind.web, pageWidth: 560);
          final room = Rect.fromLTRB(space.left, space.top + floatingGripHeight, space.right, space.bottom).inflate(1e-6);
          expect(room.contains(fit.rect.topLeft) && room.contains(fit.rect.bottomRight), isTrue, reason: '$zoom in $space');
          final most = math.min(space.width / embedWindowMin.width, (space.height - floatingGripHeight) / embedWindowMin.height);
          expect(fit.zoom, closeTo(math.min(zoom, most), 1e-9), reason: '$zoom in $space');
          expect(fit.rect.height / fit.zoom, greaterThanOrEqualTo(embedWindowMin.height - 1e-6));
          final again = fitFloating(fit.rect, space, phone: true, kind: core.EmbedKind.web, pageWidth: fit.width);
          expect(again.rect, rectMoreOrLessEquals(fit.rect, epsilon: 1e-9));
          expect(again.width, closeTo(fit.width, 1e-9));
        }
      }
    });

    test('a window at its own size stays unscaled wherever it is moved', () {
      for (var step = 0; step < 200; step++) {
        final width = 350 + step * .37;
        final fit = fitFloating(Rect.fromLTWH(100 + step * 1.1, 90.7, width, 420.3), area, phone: false, kind: core.EmbedKind.web, pageWidth: width);
        expect(fit.zoom, 1.0);
      }
    });

    test('a window floated from a tiny card is scaled up until it can be held', () {
      final fit = fitFloating(const Rect.fromLTWH(300, 300, 28, 31), area, phone: false, kind: core.EmbedKind.web, pageWidth: 560);
      expect(fit.rect.shortestSide, closeTo(floatingMinSide, 1e-9));
      expect(fit.width, 560);
      expect(fit.rect.size.aspectRatio, closeTo(28 / 31, 1e-9));
    });

    test('the chosen rectangle returns when it fits again', () {
      const chosen = Rect.fromLTWH(900, 600, 300, 200);
      const small = Rect.fromLTRB(16, 70, 600, 500);
      expect(fitFloating(chosen, small, phone: false, kind: core.EmbedKind.image, pageWidth: 340).rect, isNot(chosen));
      expect(fitFloating(chosen, area, phone: false, kind: core.EmbedKind.image, pageWidth: 340).rect, chosen);
    });

    test('the actions go above the grip, else below, else over the picture', () {
      expect(fitFloating(const Rect.fromLTWH(300, 400, 200, 150), area, phone: false, kind: core.EmbedKind.image, pageWidth: 340).bar, FloatingBarPlace.above);
      expect(fitFloating(const Rect.fromLTWH(300, 100, 200, 150), area, phone: false, kind: core.EmbedKind.image, pageWidth: 340).bar, FloatingBarPlace.below);
      expect(fitFloating(const Rect.fromLTWH(300, 100, 1000, 780), area, phone: false, kind: core.EmbedKind.image, pageWidth: 340).bar, FloatingBarPlace.over);
    });
  });

  testWidgets('a pinned picture hides the shadow of the picture under it', (tester) => onLinux(() async {
    await openCanvas(tester);
    await addImage(tester, zoom: 1, at: const Offset(600, 400));
    await addImage(tester, at: const Offset(610, 410));
    final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((widget) => widget.painter).whereType<CanvasPainter>().single;
    final [under, over] = [
      for (final embed in painter.frame.pinnedEmbeds)
        Rect.fromLTWH(embed.rect[0], embed.rect[1], embed.rect[2], embed.rect[3]),
    ];
    expect(over.contains(under.bottomRight), isTrue);
    expect(over.contains(under.topLeft), isFalse);
    Future<ByteData> drawn({required bool shadows}) async {
      (painter.presenter as TilePictures).roundEmbeds = shadows;
      final recorder = ui.PictureRecorder();
      debugDisableShadows = false;
      CanvasPainter(painter.frame, painter.presenter).paint(Canvas(recorder), desktop);
      debugDisableShadows = true;
      return (await tester.runAsync(() async {
        final image = await recorder.endRecording().toImage(desktop.width.toInt(), desktop.height.toInt());
        return image.toByteData();
      }))!;
    }
    while ((painter.presenter as TilePictures).embeds.lookup(painter.frame.pinnedEmbeds.last.assetId, 64, 1) == null) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
    }
    final plain = await drawn(shadows: false), shaded = await drawn(shadows: true);
    int shadeNear(Offset at) => [
      for (var x = at.dx.round() - 2; x <= at.dx.round() + 2; x++)
        for (var c = 0; c < 3; c++)
          (shaded.getUint8((at.dy.round() * desktop.width.toInt() + x) * 4 + c) -
              plain.getUint8((at.dy.round() * desktop.width.toInt() + x) * 4 + c)).abs(),
    ].reduce(math.max);
    expect(shadeNear(Offset(under.right, (over.top + under.bottom) / 2)), 0);
    expect(shadeNear(Offset(under.left, under.center.dy)), greaterThan(0));
    expect(shadeNear(Offset(over.right, over.center.dy)), greaterThan(0));
  }));

  testWidgets('the selection bar sits just above a pinned picture', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await addImage(tester);
    await tester.tap(find.byTooltip('Select'));
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await tester.pump();
    final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((widget) => widget.painter).whereType<CanvasPainter>().single;
    final top = painter.frame.pinnedEmbeds.single.bar(desktop)!.top;
    expect(top - tester.getRect(find.byType(SelectionActionBar)).bottom, closeTo(24, 1));
  }));

  testWidgets('fitting a picture to a smaller window writes nothing back', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    final chosen = [3000.0, 2000.0, 400.0, 300.0];
    core.moveFloatingEmbed(id: id, rect: chosen, commit: true);
    await tester.pump();
    tester.view.physicalSize = const Size(820, 1180);
    await tester.pump();
    final shown = pictureRect(tester, id);
    expect(shown.right, lessThanOrEqualTo(820));
    tester.view.physicalSize = desktop;
    await tester.pump();
    final frame = core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    expect(frame.floatingEmbeds.single.rect.toList(), chosen);
  }));

  testWidgets('a press on a floating picture never draws, erases, selects or pans, with any tool or pointer',
      (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    for (final tool in ['Pen', 'Highlighter', 'Eraser', 'Select']) {
      await tester.tap(find.byTooltip(tool).first);
      await tester.pump();
      for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
        final before = pictureRect(tester, id);
        final view = core.zoomReadout();
        final gesture = await tester.startGesture(before.center, kind: kind);
        await tester.pump();
        for (var i = 1; i <= 4; i++) {
          await gesture.moveBy(const Offset(10, 6));
          await tester.pump();
        }
        await gesture.up();
        await tester.pump();
        expect(pictureRect(tester, id), before.shift(const Offset(40, 24)), reason: '$tool $kind moves it');
        expect(core.zoomReadout(), view);
        expect(core.selectionCount(), 0);
        expect(core.canUndo(), isTrue);
      }
    }
    expect(await strokesIn(tester, Offset.zero & desktop), 0);
  }));

  testWidgets('a stroke that began on the canvas goes on under a floating picture', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    final r = pictureRect(tester, id);
    await tester.tap(find.byTooltip('Pen').first);
    await tester.pump();
    final gesture = await tester.startGesture(r.centerLeft.translate(-120, 0), kind: PointerDeviceKind.stylus);
    await tester.pump();
    for (var x = -100.0; x <= r.width + 120; x += 20) {
      await gesture.moveTo(r.centerLeft.translate(x, 0));
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
    expect(await strokesIn(tester, Offset.zero & desktop), 1);
    core.pointerDown(id: BigInt.from(901), x: 2, y: 2, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.from(901), x: desktop.width - 2, y: desktop.height - 2, tUs: BigInt.from(4000));
    core.pointerUp(id: BigInt.from(901), tUs: BigInt.from(8000));
    final box = core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero).selection!.bounds;
    expect(box[0], lessThan(r.left - 100));
    expect(box[2], greaterThan(r.right + 100), reason: 'the stroke was not cut where it met the picture');
  }));

  testWidgets('a floating picture and the palette keep to the pointer at every UI scale', (tester) => onLinux(() async {
    for (final scale in const [0.50, 0.75, 1.0, 1.25]) {
      await openCanvas(tester, uiScale: scale);
      final id = await floatImage(tester);
      final corner = find.byKey(const ValueKey('floating-resize'));
      final paletteGrip = find.byKey(const ValueKey('floating-palette-grip'));
      for (final (handle, by) in [
        (find.byKey(ValueKey('floating-grip-$id')), const Offset(60, 40)),
        (paletteGrip, const Offset(30, 20)),
      ]) {
        final from = tester.getCenter(handle);
        final drag = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
        await drag.moveBy(by / 2);
        await tester.pump();
        await drag.moveBy(by / 2);
        await tester.pump();
        expect(tester.getCenter(handle), within(distance: 0.1, from: from + by), reason: '$handle at $scale');
        await tester.pump(const Duration(seconds: 1));
        await drag.up();
        await tester.pump();
      }
      final before = tester.getRect(corner);
      final picture = pictureRect(tester, id);
      final drag = await tester.startGesture(before.center, kind: PointerDeviceKind.mouse);
      await drag.moveBy(Offset(30, 30 * picture.height / picture.width));
      await tester.pump();
      expect(tester.getRect(corner).right - before.right, closeTo(30, 0.1), reason: 'corner at $scale');
      await drag.up();
      await tester.pump();
    }
  }));

  testWidgets('writing fades the grip and resize mark while the image stays visible', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    final rect = pictureRect(tester, id);
    await tester.tap(find.byTooltip('Pen').first);
    await tester.pump();
    final grip = find.byKey(ValueKey('floating-grip-$id'));
    final resize = find.byKey(const ValueKey('floating-resize'));
    final picture = find.byKey(ValueKey('floating-picture-$id'));
    Finder fade(Finder child) => find.ancestor(of: child, matching: find.byType(AnimatedOpacity));
    final stroke = await tester.startGesture(const Offset(1100, 680), kind: PointerDeviceKind.stylus);
    await tester.pump();
    await stroke.moveBy(const Offset(30, 12));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<AnimatedOpacity>(fade(grip).first).opacity, 0.4);
    expect(tester.widget<AnimatedOpacity>(fade(resize).first).opacity, 0.12);
    expect(fade(picture), findsNothing);
    expect(pictureRect(tester, id), rect);
    await stroke.up();
    await tester.pump();
    expect(tester.widget<AnimatedOpacity>(fade(grip).first).opacity, 1);
  }));

  testWidgets('wheel and pinch over a floating picture leave the canvas still', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    final r = pictureRect(tester, id);
    final view = core.zoomReadout();
    await tester.sendEventToBinding(PointerScrollEvent(position: r.center, scrollDelta: const Offset(0, -240)));
    await tester.pump();
    expect(core.zoomReadout(), view);
    final a = await tester.startGesture(r.center.translate(-20, 0), kind: PointerDeviceKind.touch, pointer: 41);
    final b = await tester.startGesture(r.center.translate(20, 0), kind: PointerDeviceKind.touch, pointer: 42);
    await tester.pump();
    await a.moveBy(const Offset(-30, 0));
    await b.moveBy(const Offset(30, 0));
    await tester.pump();
    await a.up();
    await b.up();
    await tester.pump();
    expect(core.zoomReadout(), view);
  }));

  testWidgets('a palm the canvas would ignore is ignored on a floating picture', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    await tester.tap(find.byTooltip('Pen').first);
    await tester.pump();
    final pen = await tester.startGesture(const Offset(1100, 700), kind: PointerDeviceKind.stylus);
    await tester.pump();
    final before = pictureRect(tester, id);
    final palm = await tester.startGesture(before.center, kind: PointerDeviceKind.touch, pointer: 77);
    await tester.pump();
    await palm.moveBy(const Offset(50, 40));
    await tester.pump();
    await palm.up();
    await pen.up();
    await tester.pump();
    expect(pictureRect(tester, id), before);
  }));

  testWidgets('the grip is joined to the picture; drags move without actions; a double press shows them',
      (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    double top() => tester.getRect(find.byType(EmbedBar)).top;
    expect(tester.getRect(find.byType(EmbedBar)).bottom, closeTo(pictureRect(tester, id).top, 0.01));
    expect(gripRect(tester, id).bottom, top());
    expect(gripRect(tester, id).center.dx, pictureRect(tester, id).center.dx);
    final grip = tester.getRect(find.bySemanticsLabel(RegExp('^Show actions for ')));
    expect(grip.size, const Size(48, 48));

    await tester.dragFrom(gripRect(tester, id).center, const Offset(-60, 30), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(find.byTooltip('Pin to canvas'), findsNothing);

    for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
      for (final target in [() => pictureRect(tester, id).center, () => gripRect(tester, id).center]) {
        await tester.tapAt(target(), kind: kind);
        await tester.pump(const Duration(milliseconds: 120));
        await tester.tapAt(target(), kind: kind);
        await tester.pump();
        expect(find.byTooltip('Pin to canvas'), findsOneWidget, reason: '$kind');
        expect(gripRect(tester, id).bottom, top());
        final bar = tester.getRect(find.byKey(ValueKey('floating-actions-$id')));
        expect(bar.bottom, lessThanOrEqualTo(gripRect(tester, id).top));
        await tester.tapAt(const Offset(1200, 820), kind: kind);
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byTooltip('Pin to canvas'), findsNothing, reason: 'a press outside hides them');
      }
    }
    await tester.tapAt(pictureRect(tester, id).center);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(pictureRect(tester, id).center);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byTooltip('Pin to canvas'), findsNothing, reason: 'Esc hides them');
    for (final button in [find.byTooltip('Drag to move · double-click for actions'), find.byKey(const ValueKey('floating-resize'))]) {
      expect(tester.getSize(button).width, greaterThanOrEqualTo(48));
      expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
    }
  }));

  testWidgets('the lower left corner scales a picture with its bar and keeps its shape and its upper right corner', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    core.moveFloatingEmbed(id: id, rect: [500, 300, 240, 160], commit: true);
    await tester.pump();
    Rect card() => pictureRect(tester, id).expandToInclude(tester.getRect(find.byType(EmbedBar)));
    final before = card();
    Future<Rect> pull(Offset by) async {
      await tester.dragFrom(pictureRect(tester, id).bottomLeft + const Offset(10, -10), by, kind: PointerDeviceKind.mouse);
      await tester.pump();
      final after = pictureRect(tester, id);
      expect(after.width / after.height, closeTo(1.5, 1e-3));
      if (after.width > floatingMinSide) expect(card().topRight, offsetMoreOrLessEquals(before.topRight, epsilon: 0.01));
      expect(after.right, closeTo(before.right, 0.01));
      return after;
    }

    expect((await pull(Offset(-60, 60 * before.height / before.width))).width, closeTo(300, 0.01));
    expect((await pull(const Offset(900, -900))).width, closeTo(floatingMinSide, 0.01));
  }));

  testWidgets('the smallest pictures still move from their middle and grip, and grow from both corners',
      (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    for (final size in const [Size(96, 96), Size(96, 64), Size(96, 54), Size(96, 30), Size(54, 96), Size(44, 96)]) {
      final start = const Offset(600, 400) & size;
      Future<Rect> drag(Offset from, Offset by) async {
        core.moveFloatingEmbed(id: id, rect: [start.left, start.top, start.width, start.height], commit: true);
        await tester.pump(const Duration(seconds: 1));
        expect(pictureRect(tester, id), rectMoreOrLessEquals(start, epsilon: 0.01));
        await tester.dragFrom(from, by, kind: PointerDeviceKind.mouse);
        await tester.pump();
        return pictureRect(tester, id);
      }

      const by = Offset(30, 20);
      for (final from in [start.center.translate(0, -2), start.topCenter.translate(0, -12)]) {
        expect(await drag(from, by), rectMoreOrLessEquals(start.shift(by), epsilon: 0.01), reason: '$size from $from');
      }
      expect((await drag(start.bottomRight.translate(-6, -6), by)).width, greaterThan(start.width), reason: '$size');
      expect((await drag(start.bottomLeft.translate(6, -6), const Offset(-30, 20))).width, greaterThan(start.width), reason: '$size');
    }
  }));

  testWidgets('actions of a lower picture show above the one over it, and touching never reorders',
      (tester) => onLinux(() async {
    await openCanvas(tester);
    final lower = await floatImage(tester);
    core.moveFloatingEmbed(id: lower, rect: [500, 300, 240, 180], commit: true);
    final upper = await floatImage(tester, zoom: 1, at: const Offset(800, 500));
    core.moveFloatingEmbed(id: upper, rect: [480, 150, 240, 200], commit: true);
    await tester.pump();
    final order = floatingOrder();
    expect(order, [lower, upper]);

    final visible = Offset(520, pictureRect(tester, lower).center.dy + 20);
    await tester.dragFrom(visible, const Offset(10, 0));
    await tester.pump();
    expect(floatingOrder(), order);
    await tester.tapAt(visible);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(visible);
    await tester.pump();
    expect(floatingOrder(), order);
    final pin = find.byTooltip('Pin to canvas');
    expect(pin, findsOneWidget);
    expect(tester.getRect(pin).overlaps(pictureRect(tester, upper)), isTrue,
        reason: 'the bar sits where the upper picture is, and still takes the press');
    await tester.tap(pin);
    await tester.pump();
    expect(floatingOrder(), [upper]);
  }));

  testWidgets('Layer opens for one picture and explains; with two it moves and disables at the ends',
      (tester) => onLinux(() async {
    await openCanvas(tester);
    final first = await floatImage(tester);
    await tester.tapAt(pictureRect(tester, first).center);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(pictureRect(tester, first).center);
    await tester.pump();
    await tester.tap(find.byTooltip('Layer: move up or down'));
    await tester.pump();
    expect(find.text('Float or clone another image to change the order.'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(LayerMenu), findsNothing);

    final second = await floatImage(tester, zoom: 1, at: pictureRect(tester, first).topCenter);
    expect(floatingOrder(), [first, second]);
    await tester.tapAt(pictureRect(tester, first).bottomCenter.translate(0, -4));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(pictureRect(tester, first).bottomCenter.translate(0, -4));
    await tester.pump();
    await tester.tap(find.byTooltip('Layer: move up or down'));
    await tester.pump();
    InkWell row(String step) => tester.widget<InkWell>(find.byKey(ValueKey('layer-$step')));
    expect(row('up').onTap, isNotNull);
    expect(row('down').onTap, isNull);
    await tester.tap(find.byKey(const ValueKey('layer-up')));
    await tester.pump();
    expect(floatingOrder(), [second, first]);
    expect(row('up').onTap, isNull);
    expect(row('bottom').onTap, isNotNull);
    core.undo();
    coreChanged(tester);
    await tester.pump();
    expect(floatingOrder(), [first, second]);
  }));

  testWidgets('the Layer keys move the focused floating picture or the one selected image', (tester) => onLinux(() async {
    await openCanvas(tester);
    final a = await floatImage(tester);
    final b = await floatImage(tester, zoom: 1, at: const Offset(300, 300));
    await tester.tapAt(pictureRect(tester, a).bottomRight.translate(-60, -4));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(floatingOrder(), [b, a]);
  }));

  testWidgets('undo waits while a floating picture is being dragged', (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    final start = pictureRect(tester, id);
    final gesture = await tester.startGesture(start.center, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await gesture.moveBy(const Offset(80, 40));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.byKey(ValueKey('floating-picture-$id')), findsOneWidget, reason: 'the float was not undone mid-drag');
    await gesture.moveBy(const Offset(20, 10));
    await gesture.up();
    await tester.pump();
    expect(pictureRect(tester, id), start.shift(const Offset(100, 50)));
    core.undo();
    coreChanged(tester);
    await tester.pump();
    expect(pictureRect(tester, id), start);
  }));

  testWidgets('phone Clone stays clear of the palette, side dock, gauge and minimized button through undo',
      (tester) => onLinux(() async {
    const size = Size(375, 740);
    await openCanvas(tester, size: size);
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    final first = await floatImage(tester);
    final id = await floatImage(tester, zoom: 1);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();

    Future<Finder> showClone(int id) async {
      final picture = pictureRect(tester, id);
      final at = picture.bottomRight - const Offset(56, 16);
      await tester.tapAt(at);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(at);
      await tester.pump();
      final bar = tester.getRect(find.byKey(ValueKey('floating-actions-$id')));
      for (final control in [CanvasDock, DepthGauge, FloatingPalette, MinimizedButton]) {
        final finder = find.byType(control);
        if (finder.evaluate().isNotEmpty) expect(bar.overlaps(tester.getRect(finder)), isFalse, reason: '$control');
      }
      final clone = find.byTooltip('Clone (Ctrl+D)').hitTestable();
      expect(clone, findsOneWidget);
      expect(tester.getSize(clone).shortestSide, greaterThanOrEqualTo(48));
      return clone;
    }

    expect(find.byKey(ValueKey('floating-picture-$first')), findsNothing);
    await tester.tap(await showClone(id));
    await tester.pump();
    final copy = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero)
        .floatingEmbeds.singleWhere((e) => e.state == core.FloatingState.open).id;
    expect(copy, isNot(anyOf(id, first)));
    expect(find.byKey(ValueKey('floating-picture-$id')), findsNothing);
    await showClone(copy);
    core.undo();
    coreChanged(tester);
    await tester.pump();
    expect(find.byKey(ValueKey('floating-picture-$copy')), findsNothing);
    expect(core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero)
        .floatingEmbeds.where((e) => e.state == core.FloatingState.open), isEmpty);
    core.redo();
    coreChanged(tester);
    await tester.pump();
    expect(find.byKey(ValueKey('floating-picture-$copy')), findsOneWidget);
    expect(find.byKey(ValueKey('floating-picture-$id')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('picture, grip, actions and Layer menu stay on screen and clear of the app controls at every size, '
      'dock edge and theme', (tester) => onLinux(() async {
    for (final size in const [Size(375, 740), Size(820, 1180), Size(1180, 820), desktop]) {
      for (final dock in ToolPosition.values) {
        for (final dark in [false, true]) {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          await tester.pumpWidget(const SizedBox.shrink());
          core.loadScene(seed: BigInt.zero, strokes: 0);
          await tester.pumpWidget(MaterialApp(
            theme: CanvelisTheme.light(),
            darkTheme: CanvelisTheme.dark(),
            themeMode: dark ? ThemeMode.dark : ThemeMode.light,
            home: MediaQuery(
              data: MediaQueryData(size: size, disableAnimations: true),
              child: CanvasScreen(inkLayer: false, settings: DeviceSettings(penPopupShown: true,
                defaultToolPosition: dock, seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
                onUpdateSettings: (next) async => next),
            ),
          ));
          await tester.pump();
          await tester.tap(find.byTooltip('Select'));
          await tester.pump();
          final id = await addImage(tester, zoom: 3);
          core.selectEmbeds(ids: [id]);
          coreChanged(tester);
          await tester.pump();
          final bar = tester.getRect(find.byType(SelectionActionBar));
          expect(bar.left >= 0 && bar.right <= size.width, isTrue, reason: '$size $dock: selection bar $bar is cut off');
          for (final control in [find.byType(CanvasDock), find.byType(DepthGauge)]) {
            expect(bar.overlaps(tester.getRect(control)), isFalse,
                reason: '$size $dock: selection bar $bar covers ${tester.getRect(control)}');
          }
          expect(core.floatEmbed(id: id), isTrue);
          coreChanged(tester);
          await tester.pump();
          final where = '$size $dock ${dark ? 'dark' : 'light'}';
          final screen = Offset.zero & size;
          final controls = [
            tester.getRect(find.byType(CanvasDock)),
            tester.getRect(find.byType(CanvasTopBar)),
            tester.getRect(find.byType(DepthGauge)),
          ];
          await tester.tapAt(pictureRect(tester, id).center);
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tapAt(pictureRect(tester, id).center);
          await tester.pump();
          await tester.tap(find.byTooltip('Layer: move up or down'));
          await tester.pump();
          final shown = [
            pictureRect(tester, id), gripRect(tester, id),
            tester.getRect(find.byKey(ValueKey('floating-actions-$id'))),
            tester.getRect(find.byType(LayerMenu)),
          ];
          for (final rect in shown) {
            expect(screen.contains(rect.topLeft) && screen.contains(rect.bottomRight.translate(-0.01, -0.01)), isTrue,
                reason: '$where: $rect is cut off');
            for (final control in shown.indexOf(rect) == 3 ? const <Rect>[] : controls) {
              expect(rect.overlaps(control), isFalse, reason: '$where: $rect is under $control');
            }
          }
          for (final button in [find.byTooltip('Pin to canvas'), find.byTooltip('Clone (Ctrl+D)'),
              find.byTooltip('Layer: move up or down'),
              find.byKey(const ValueKey('floating-resize'))]) {
            expect(tester.getSize(button.first).shortestSide, greaterThanOrEqualTo(48), reason: where);
          }
          final painted = find.byWidgetPredicate((w) => w is DepthGauge || w is CanvasMinimapOverlay ||
              w is FloatingPalette || w is CanvasDock || w is LayerMenu).evaluate().map((e) => e.widget.runtimeType);
          expect(painted.last, LayerMenu, reason: '$where: $painted');
          final menu = tester.getRect(find.byType(LayerMenu));
          for (final at in [menu.topLeft.translate(4, 4), menu.center, menu.bottomRight.translate(-4, -4)]) {
            expect(tester.hitTestOnBinding(at).path.any((e) => e.target == tester.renderObject(find.byType(LayerMenu))),
                isTrue, reason: '$where: something covers the Layer menu at $at');
          }
          expect(BrandTokens.of(tester.element(find.byType(FloatingLayer))).surface,
              (dark ? BrandTokens.dark : BrandTokens.light).surface, reason: where);
        }
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }));
}
