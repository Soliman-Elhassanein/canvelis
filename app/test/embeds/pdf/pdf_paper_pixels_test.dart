import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/retained_ink.dart' show pageRect;
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/settings.dart' show CanvasSetupDefaults;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pump.dart';
import '../../support/web_pages.dart' show webPicturePng;

core.FrameOut _frame() => core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);

Rect _firstSheet() {
  core.newConfiguredCanvas(config: const CanvasSetupDefaults(paperColor: 0xffdceafa).toNewCanvasConfig());
  _frame();
  core.addPage(afterActive: true);
  core.jumpToPage(index: 0, fitMode: 1);
  core.pan(dx: 0, dy: desktop.height / 2 - pageRect(_frame().pages.first).bottom);
  return pageRect(_frame().pages.first);
}

Future<List<int>> _pixels(WidgetTester tester, Offset center) async {
  final colors = await tester.runAsync(() async {
    final image = await captureImage(tester.element(find.byType(MaterialApp)));
    try {
      final pixels = (await image.toByteData())!;
      return [
        for (var y = center.dy.round() - 4; y < center.dy.round() + 4; y++)
          for (var x = center.dx.round() - 4; x < center.dx.round() + 4; x++)
            pixels.getUint32(4 * (y * image.width + x)),
      ];
    } finally {
      image.dispose();
    }
  });
  return colors!;
}

Future<void> _expectWhite(WidgetTester tester, Offset center, String phase) async {
  expect(await _pixels(tester, center), everyElement(0xffffffff), reason: phase);
}

Future<void> _scroll(WidgetTester tester, int id, Rect card) async {
  final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
  await wheel(tester, card.center, 16);
  await pumpWork(tester, () => pdfs.readingOf(id)?.drawn == true);
  await tester.pump();
}

Future<void> _checkShading(WidgetTester tester, int id, Rect card, Offset sample, Offset white) async {
  await _expectWhite(tester, white, 'unshaded paper before scrolling');
  final before = await _pixels(tester, sample);
  expect(before, everyElement(lessThan(0xffffffff)), reason: 'the resting picture shows the intended shading');
  final down = core.pdfEmbed(id: id)!.down;
  await _scroll(tester, id, card);
  await _expectWhite(tester, white, 'unshaded paper during scrolling');
  final live = await _pixels(tester, sample);

  await tester.pump(const Duration(seconds: 3));
  await pumpWork(tester, () => core.pdfEmbed(id: id)!.down > down);
  expect(core.pdfEmbed(id: id)!.down, greaterThan(down));
  await _expectWhite(tester, white, 'unshaded paper after scrolling');
  final settled = await _pixels(tester, sample);
  await close(tester);
  expect(settled, before, reason: 'the settled page preserves the shading');
  expect(live, before, reason: 'the live page preserves the shading');
}

void main() {
  setUpPdfWindows();

  testWidgets('pinned PDF overflow stays faint beyond the sheet while scrolling and after settling', (tester) async {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    _frame();
    core.jumpToPage(index: 0, fitMode: 1);
    final edge = pageRect(_frame().pages.single).right;
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [edge - 420, 150, 540, 500]), isTrue);
    await open(tester);
    final frame = _frame();
    final sheet = pageRect(frame.pages.single);
    final card = frame.pinned.single.pictureRect;
    final outside = card.topRight + const Offset(-50, 36);
    final inside = card.topRight + const Offset(-190, 36);
    expect(sheet.contains(outside), isFalse);
    expect(sheet.contains(inside), isTrue);
    await _checkShading(tester, id, card, outside, inside);
  });

  testWidgets('a picture across the PDF edge fades once with the sheet overflow', (tester) async {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults().toNewCanvasConfig());
    _frame();
    core.jumpToPage(index: 0, fitMode: 1);
    final edge = pageRect(_frame().pages.single).right;
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [edge - 420, 150, 540, 500]), isTrue);
    final bytes = await webPicturePng(tester);
    final ticket = core.beginAddImages(at: (edge - 10, 350));
    final intake = await tester.runAsync(() => core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket)));
    final image = core.addImages(ticket: ticket, items: [intake!.item!]).added.single;
    expect(core.resizePinnedEmbed(id: image, rect: [edge - 210, 200, 400, 300], commit: true), isTrue);
    await open(tester);
    final beside = await _pixels(tester, Offset(edge + 160, 350));
    expect(await _pixels(tester, Offset(edge - 50, 350)), everyElement(0x3366ccff));
    expect(beside, everyElement(isNot(0x3366ccff)));
    expect(await _pixels(tester, Offset(edge + 60, 350)), beside);
    await close(tester);
  });

  testWidgets('a pinned PDF extending into the next sheet leaves that sheet visible', (tester) async {
    final sheet = _firstSheet();
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [sheet.center.dx - 120, sheet.bottom - 300, 540, 500]), isTrue);
    await open(tester);
    final frame = _frame();
    final next = pageRect(frame.pages.last);
    final under = next.topCenter + const Offset(70, 50);
    expect(frame.pages.first.pinnedEmbeds.single.pictureRect.contains(under), isTrue);
    final clear = await _pixels(tester, next.topLeft + const Offset(50, 50));
    expect(clear, everyElement(lessThan(0xffffffff)));
    expect(await _pixels(tester, under), clear);
    await close(tester);
  });

  testWidgets('clicks and wheel events on the next sheet bypass a clipped PDF', (tester) async {
    final sheet = _firstSheet();
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [sheet.center.dx - 120, sheet.bottom - 300, 540, 500]), isTrue);
    await open(tester);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final frame = _frame();
    final next = pageRect(frame.pages.last);
    final under = next.topCenter + const Offset(70, 50);
    expect(frame.pages.first.pinnedEmbeds.single.pictureRect.contains(under), isTrue);
    final place = pdfs.readingOf(id)!.place;
    await click(tester, under);
    expect(pdfs.focused, isNull);
    expect(pdfs.lastTouched, isNull);
    await wheel(tester, under, 40);
    expect(pdfs.readingOf(id)!.place, place);
    expect(pdfs.lastTouched, isNull);
    final moved = _frame();
    expect(pageRect(moved.pages.last), isNot(next));

    final owner = pageRect(moved.pages.first);
    final edge = owner.bottomCenter + const Offset(70, -2);
    expect(moved.pages.first.pinnedEmbeds.single.pictureRect.contains(edge), isTrue);
    await click(tester, edge);
    expect(pdfs.focused, id);
    await wheel(tester, edge, 16);
    final scrolled = pdfs.readingOf(id)!.place;
    expect(scrolled.down, greaterThan(place.down));
    await wheel(tester, edge + const Offset(0, 4), 16);
    expect(pdfs.readingOf(id)!.place, scrolled);
    await close(tester);
  });

  testWidgets('a clipped PDF on the second sheet lets the visible PDF underneath scroll', (tester) async {
    final sheet = _firstSheet();
    final lower = add(link: 'reading.pdf', pages: [(2, 7)]);
    final upper = add();
    expect(core.pinEmbed(id: lower, shown: [480, sheet.bottom - 300, 540, 500]), isTrue);
    expect(core.pinEmbed(id: upper, shown: [480, sheet.bottom - 200, 540, 500]), isTrue);
    await open(tester);
    final frame = _frame();
    final at = pageRect(frame.pages.first).bottomCenter + const Offset(70, -60);
    expect(frame.pages.first.pinnedEmbeds.single.id, lower);
    expect(frame.pages.last.pinnedEmbeds.single.id, upper);
    expect(frame.pinned.every((embed) => embed.pictureRect.contains(at)), isTrue);
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    await click(tester, at);
    expect(pdfs.focused, lower);
    await wheel(tester, at, 40);
    expect(pdfs.readingOf(lower)!.place.down, greaterThan(0));
    expect(pdfs.readingOf(upper)!.place.down, 0);
    await close(tester);
  });

  testWidgets('faint ink from the first sheet shows through PDF overflow from the second', (tester) async {
    final first = _firstSheet();
    final gap = (first.bottom + pageRect(_frame().pages.last).top) / 2;
    core.setTool(tool: core.Tool.draw);
    core.setPenStyle(color: 0xffff0000, widthPx: 44);
    core.pointerDown(id: BigInt.one, x: 700, y: first.bottom - 100, pressure: 1, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 700, y: first.bottom + 40, pressure: 1, tUs: BigInt.from(8000));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(12000));
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [210, first.bottom - 150, 540, 500]), isTrue);
    await open(tester);
    final point = Offset(700, gap);
    expect(_frame().pages.last.pinnedEmbeds.single.pictureRect.contains(point), isTrue);
    final clear = await _pixels(tester, Offset(660, gap));
    final ink = await _pixels(tester, point);
    int green(int rgba) => (rgba >> 16) & 255;
    expect(ink.map(green), everyElement(lessThan(green(clear.first))));
    await close(tester);
  });

  testWidgets('an adjacent card shadow stays on pinned PDF paper while scrolling and after settling', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.setPdfView(id: id, page: 2, down: .03, across: 0, zoom: 1), isTrue);
    expect(core.pinEmbed(id: id, shown: [300, 250, 540, 500]), isTrue);
    final lower = _frame().pinned.single.pictureRect;
    final other = add();
    expect(core.pinEmbed(id: other, shown: [lower.right - 230, lower.top - 201, 220, 200]), isTrue);
    final disabled = debugDisableShadows;
    debugDisableShadows = false;
    try {
      await open(tester);
      final cards = _frame().pinned;
      final card = cards.firstWhere((item) => item.id == id).pictureRect;
      final above = cards.firstWhere((item) => item.id == other).pictureRect;
      expect(card.top - above.bottom, closeTo(1, 0.001));
      final shadow = card.topRight + const Offset(-100, 8);
      final white = card.topRight + const Offset(-100, 44);
      await _checkShading(tester, id, card, shadow, white);
    } finally {
      debugDisableShadows = disabled;
    }
  });

  testWidgets('pinned PDF paper stays white through scrolling, settling and canvas zoom', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
    await open(tester);
    final card = _frame().pinned.single.pictureRect;
    final paper = card.topRight + const Offset(-50, 110);
    await _expectWhite(tester, paper, 'initial picture');

    await _scroll(tester, id, card);
    final moved = paper - const Offset(0, 16);
    await _expectWhite(tester, moved, 'live scroll');

    await tester.pump(const Duration(seconds: 3));
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.down, greaterThan(0));
    await _expectWhite(tester, moved, 'after scrolling settles');

    core.zoomAt(x: moved.dx, y: moved.dy, factor: 1.25);
    coreChanged(tester);
    await wait(tester);
    await _expectWhite(tester, moved, 'zoom anchored on the same paper');
    await close(tester);
  });
}
