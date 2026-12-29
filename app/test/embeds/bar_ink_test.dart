import 'dart:ui' show PointerDeviceKind, SemanticsAction;

import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/floating_embeds.dart' show addImage, settings;
import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart' show loadTextFonts;
import '../support/web_pages.dart';

Future<Color> pixel(WidgetTester tester, Offset at) async => (await tester.runAsync(() async {
  final image = await captureImage(tester.element(find.byType(MaterialApp)));
  final bytes = (await image.toByteData())!;
  final i = (at.dy.round() * image.width + at.dx.round()) * 4;
  image.dispose();
  return Color.fromARGB(255, bytes.getUint8(i), bytes.getUint8(i + 1), bytes.getUint8(i + 2));
}))!;

void main() {
  setUpAll(RustLib.init);
  setUpAll(loadTextFonts);

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('ink crosses a pinned image and disappears below it at $width', (tester) async {
      final canvas = WebCanvas(tester, size: Size(width, 800));
      await canvas.show(settings: settings, theme: width == 820 ? CanvelisTheme.dark() : CanvelisTheme.light());
      await tester.tap(find.byTooltip('Select'));
      await tester.pump();
      final id = await addImage(tester, zoom: 5);
      await tester.pump();
      final bar = canvas.frame.pinned.single.pictureRect;
      final point = bar.center;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await settlePill(tester);
      final surface = await pixel(tester, point);
      core.setTool(tool: core.Tool.draw);
      const red = Color(0xffef3344);
      core.setPenStyle(color: red.toARGB32(), widthPx: 10);
      core.pointerDown(id: BigInt.one, x: point.dx, y: bar.top - 40, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: point.dx, y: bar.bottom + 90, tUs: BigInt.from(20000));
      coreChanged(tester);
      await tester.pump();
      await tester.pump();
      final wet = await pixel(tester, point);
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(30000));
      coreChanged(tester);
      await tester.pump();
      final dry = await pixel(tester, point);
      expect(core.reorderEmbed(id: id, step: core.LayerStep.top), isTrue);
      coreChanged(tester);
      await tester.pump();
      expect(await pixel(tester, point), surface);
      expect(wet, red);
      expect(dry, red);
      core.undo();
      core.zoomAt(x: point.dx, y: point.dy, factor: 1.2);
      core.pan(dx: 16, dy: 20);
      coreChanged(tester);
      await tester.pump();
      final shifted = canvas.frame.pinned.single.pictureRect.center;
      expect(shifted, isNot(point));
      expect(await pixel(tester, shifted), red);
      await canvas.close();
    }, variant: onLinux);
  }

  testWidgets('a pill over ink keeps its rename action and takes only strokes starting on it', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(settings: settings);
    await addImage(tester, zoom: 5);
    final card = canvas.frame.pinned.single;
    final bar = card.pictureRect;
    await canvas.stroke([bar.topCenter - const Offset(0, 70), bar.bottomCenter + const Offset(0, 50)],
        kind: PointerDeviceKind.stylus);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    await settlePill(tester);
    await tester.tapAt(tester.getCenter(pillOf(card.id)), kind: PointerDeviceKind.mouse);
    await settlePill(tester);
    final name = find.bySemanticsLabel(card.name);
    expect(tester.getSemantics(name).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    final before = core.debugSessionStats().strokeCount;
    const by = Offset(50, 40);
    await tester.tapAt(tester.getCenter(gripOf(card.id)), kind: PointerDeviceKind.mouse);
    await settlePill(tester);
    await tester.drag(pillOf(card.id), by, kind: PointerDeviceKind.stylus);
    await tester.pump();
    await tester.pump();
    expect(core.debugSessionStats().strokeCount, before);
    expect(canvas.frame.pinned.single.pictureRect.center, within(distance: .01, from: bar.center + by));
    await canvas.close();
  }, variant: onLinux);

  testWidgets('a new image leaves older ink above its top edge visible', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(settings: settings);
    core.setTool(tool: core.Tool.draw);
    core.setPenStyle(color: 0xffff0000, widthPx: 2);
    core.pointerDown(id: BigInt.one, x: 590, y: 371, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 610, y: 371, tUs: BigInt.from(20000));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(30000));
    coreChanged(tester);
    await tester.pump();
    await addImage(tester, zoom: 5);
    await tester.pump();
    final card = canvas.frame.pinned.single;
    expect(card.inkFrom, isNull);
    final bar = card.pictureRect;
    const onLine = Offset(600, 255);
    expect(bar.contains(onLine), isFalse);
    expect(await pixel(tester, onLine), isNot(await pixel(tester, onLine + const Offset(0, 14))));
    await canvas.close();
  }, variant: onLinux);

  testWidgets('a live website shows highlighter only outside the card above it', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(settings: settings);
    await canvas.pin('low.example', const Rect.fromLTWH(300, 350, 600, 300));
    await canvas.press(const Offset(400, 450));
    canvas.pages.single.loaded();
    await canvas.pages.single.draw(tester, webPicture);
    await tester.pump();
    final bar = canvas.frame.pinned.single.pictureRect;
    final left = bar.centerLeft + const Offset(180, 8);
    final right = bar.centerRight - const Offset(150, 8);
    final surface = await pixel(tester, left);
    core.setTool(tool: core.Tool.highlight);
    core.setHighlighterStyle(color: 0xff11bb22, widthPx: 16);
    core.pointerDown(id: BigInt.two, x: bar.left - 30, y: left.dy, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.two, x: bar.right + 30, y: left.dy, tUs: BigInt.from(20000));
    coreChanged(tester);
    await tester.pump();
    final wet = await pixel(tester, left);
    expect(wet, isNot(surface));
    core.pointerUp(id: BigInt.two, tUs: BigInt.from(30000));
    coreChanged(tester);
    await tester.pump();
    expect(await pixel(tester, left), wet);
    final high = await canvas.pin('high.example', Rect.fromCenter(center: right, width: 320, height: 220));
    expect(core.reorderEmbed(id: high, step: core.LayerStep.top), isTrue);
    coreChanged(tester);
    await tester.pump();
    for (var i = 0; i < 50 && await pixel(tester, right) != webPicture; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(await pixel(tester, right), webPicture);
    expect(await pixel(tester, left), wet);
    await canvas.close();
  }, variant: onLinux);
}
