import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/ink_replay.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

FrameOut frame(double x, int paper) => FrameOut(
  pinnedEmbeds: const [], floatingEmbeds: const [], tiles: const [],
  activeMesh: Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0)),
  spaceKind: SpaceKind.infinite, pages: const [], activePageIndex: 0, pageCount: 0,
  infinitePaper: PaperSpecOut(pattern: PaperPattern.blank, paperColor: paper, basePattern: PaperPattern.blank,
      spacingMm: 5, marginEnabled: false, marginMm: 20, lineColor: 0xff555555, imageCoverFit: false),
  replay: [ReplayGroup(index: 0, page: BigInt.zero, revision: BigInt.one, first: 0, members: BigInt.one, x: x, y: 0, scale: 1)],
);

void main() {
  testWidgets('photos in the gap retain page order when only one page has replay ink', (tester) async {
    final replay = InkReplay();
    addTearDown(replay.dispose);
    final base = frame(0, 0xffffffff);
    final key = GlobalKey();
    PageFrameOut page(int id, double top, double photoTop) => PageFrameOut(
      pinnedEmbeds: [EmbedFrame(id: id, name: 'photo', assetId: id, textStamp: 0, kind: EmbedKind.image, pageWidth: 0,
        rect: Float64List.fromList([id == 9 ? 5 : 35, photoTop, 60, 60]), fullLength: false, damaged: false, selected: false, seeThrough: false)],
      pageId: BigInt.from(id), pageNumber: id, rectScreen: Float32List.fromList([0, top, 100, top + 50]),
      paper: base.infinitePaper!, tiles: const [], activeMesh: base.activeMesh, hasOverflow: true,
    );
    final pages = [page(9, 0, 28), page(2, 86, 48)];
    Color color(int id) => id == 9 ? const Color(0xffff0000) : const Color(0xff0000ff);
    for (final id in [0, 9, 0, 2, 0]) {
      final view = FrameOut(pinnedEmbeds: const [], floatingEmbeds: const [], tiles: const [], activeMesh: base.activeMesh,
        spaceKind: SpaceKind.pages, pages: pages, activePageIndex: 0, pageCount: 2,
        replay: id == 0 ? null : [ReplayGroup(index: 0, page: BigInt.from(id), revision: BigInt.from(id),
          first: 0, members: BigInt.one, x: 0, y: id == 9 ? 0 : 86, scale: 1)]);
      final desk = ReplayCards(view).desk;
      final layer = replay.layer(view, view, BigInt.from(20000), const Color(0xff000000), HighlighterOverlap.blend,
          (_, _) => [ReplayStroke(start: BigInt.zero, end: BigInt.one, color: 0xff00ff00, highlight: false, count: 2,
            points: Float32List.fromList([5, 5, 15, 5, 15, 15, 5, 15]), contours: Uint32List.fromList([4]))],
          paintCard: (canvas, card, _) => canvas.drawRect(card.pictureRect, ui.Paint()..color = color(card.id)));
      await tester.pumpWidget(Center(child: RepaintBoundary(key: key, child: SizedBox(width: 100, height: 136,
          child: Stack(alignment: Alignment.topLeft, children: [
            for (final sheet in pages)
              if (!desk.containsKey(sheet.pageId))
                Positioned.fromRect(rect: sheet.pinnedEmbeds.single.pictureRect,
                    child: ColoredBox(color: color(sheet.pinnedEmbeds.single.id).withValues(alpha: .32))),
            ?layer,
          ])))));
      final image = (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
      final data = (await tester.runAsync(() => image.toByteData()))!;
      image.dispose();
      for (final y in [58, 68, 78]) {
        for (final (x, rgba) in [(20, [82, 0, 0, 82]), (50, [56, 0, 82, 138]), (80, [0, 0, 82, 82])]) {
          for (final (channel, value) in rgba.indexed) {
            expect(data.getUint8((y * 100 + x) * 4 + channel), closeTo(value, 2), reason: 'replay page $id at ($x, $y)');
          }
        }
      }
    }
  });

  testWidgets('replay respects rounded cards and fades both timed and permanent overflow only on the desk', (tester) async {
    final replay = InkReplay();
    addTearDown(replay.dispose);
    final base = frame(0, 0xffffffff);
    final card = EmbedFrame(id: 3, name: 'cover', assetId: 1, textStamp: 0, kind: EmbedKind.image, pageWidth: 0,
        rect: Float64List.fromList([10, 5, 40, 40]), fullLength: false, damaged: false, selected: false, inkFrom: 0, seeThrough: false);
    PageFrameOut page(int id, double left, double right) => PageFrameOut(
      pinnedEmbeds: id == 1 ? [card] : const [], pageId: BigInt.from(id), pageNumber: id,
      rectScreen: Float32List.fromList([left, 0, right, 50]), paper: base.infinitePaper!, tiles: const [],
      activeMesh: base.activeMesh, hasOverflow: id == 1,
    );
    final view = FrameOut(pinnedEmbeds: const [], floatingEmbeds: const [], tiles: const [], activeMesh: base.activeMesh,
      spaceKind: SpaceKind.pages, pages: [page(1, 0, 60), page(2, 80, 100)], activePageIndex: 0, pageCount: 2,
      replay: [
        for (var i = 0; i < 2; i++)
          ReplayGroup(index: i, page: BigInt.one, revision: BigInt.from(i + 1), first: 0, members: BigInt.one,
              cardsBelow: i == 0 ? 0 : null, x: 0, y: 0, scale: 1),
      ]);
    ReplayStroke band(double top, double bottom, int count, {bool yellow = false}) => ReplayStroke(
      start: BigInt.from(10), end: BigInt.from(20), color: yellow ? 0xfff5c518 : 0xff1565c0, highlight: yellow, count: count,
      points: Float32List.fromList([0, top, 99, top, 99, bottom, 0, bottom]), contours: Uint32List.fromList([4]),
    );
    final key = GlobalKey();
    for (final at in [20, 20000, 0, 20]) {
      final layer = replay.layer(view, view, BigInt.from(at), const Color(0xff153083), HighlighterOverlap.blend,
          (i, _) => i == 0 ? [band(5, 21, 2), band(19, 31, 0)] : [
            band(33, 38, 0), band(41, 48, 0), band(41, 48, 2, yellow: true),
          ]);
      await tester.pumpWidget(Center(child: RepaintBoundary(key: key, child: SizedBox(width: 100, height: 50,
          child: Stack(alignment: Alignment.topLeft, children: [?layer])))));
      final image = (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
      final data = (await tester.runAsync(() => image.toByteData()))!;
      image.dispose();
      int alpha(int x, int y) => data.getUint8((y * 100 + x) * 4 + 3);
      expect(alpha(30, 15), 0);
      expect(alpha(30, 25), 0);
      expect(alpha(30, 35), 255);
      expect(alpha(11, 6), at == 0 ? closeTo(41, 1) : equals(255));
      expect(alpha(70, 15), closeTo(at == 0 ? 13 : 82, 1));
      expect(alpha(70, 20), closeTo(82, 1));
      expect(alpha(70, 25), closeTo(82, 1));
      expect(alpha(90, 15), 0);
      expect(alpha(90, 25), 0);
      expect(alpha(70, 44), closeTo(82, 1));
      if (at >= 20) {
        for (final (channel, value) in [21, 101, 158].indexed) {
          expect(data.getUint8((44 * 100 + 70) * 4 + channel), closeTo(value * .32, 2));
        }
      }
    }
  });

  testWidgets('a raised image covers timed and permanent ink once, including after a long pan', (tester) async {
    final base = frame(0, 0xffffffff);
    final key = GlobalKey();
    final picture = ui.PictureRecorder();
    ui.Canvas(picture)
      ..drawRect(const Rect.fromLTWH(16, 0, 16, 60), ui.Paint()..color = const Color(0x80ff0000))
      ..drawRect(const Rect.fromLTWH(32, 0, 28, 60), ui.Paint()..color = const Color(0xffff0000));
    final source = picture.endRecording();
    final image = source.toImageSync(60, 60);
    source.dispose();
    addTearDown(image.dispose);
    for (final rgba in [true, false]) {
      final replay = InkReplay();
      addTearDown(replay.dispose);
      for (final shift in [0.0, -32.0]) {
        final card = EmbedFrame(id: 3, name: 'cover', assetId: 1, textStamp: 0, kind: EmbedKind.image, pageWidth: 0,
            rect: Float64List.fromList([50 + shift, 0, 60, 60]), fullLength: false, damaged: false,
            selected: false, inkFrom: 0, seeThrough: rgba);
        final view = FrameOut(pinnedEmbeds: [card], floatingEmbeds: const [], tiles: const [], activeMesh: base.activeMesh,
          spaceKind: SpaceKind.infinite, infinitePaper: base.infinitePaper, pages: const [], activePageIndex: 0, pageCount: 0,
          replay: [ReplayGroup(index: 0, page: BigInt.zero, revision: BigInt.one, first: 0, members: BigInt.from(3),
              cardsBelow: 0, x: shift, y: 0, scale: 1)]);
        ReplayStroke band(double top, double bottom, int count, int color) => ReplayStroke(
          start: BigInt.zero, end: BigInt.one, color: color, highlight: false, count: count,
          points: Float32List.fromList([0, top, 200, top, 200, bottom, 0, bottom]), contours: Uint32List.fromList([4]),
        );
        final layer = replay.layer(view, view, BigInt.from(20000), const Color(0xff000000), HighlighterOverlap.blend,
            (_, _) => [band(18, 32, 2, 0xff00ff00), band(30, 42, 0, 0xff0000ff)],
            paintCard: (canvas, embed, desk) => canvas.drawImage(image, Offset(embed.rect.first, 0), ui.Paint()));
        await tester.pumpWidget(Center(child: RepaintBoundary(key: key, child: SizedBox(width: 120, height: 60,
            child: Stack(alignment: Alignment.topLeft, children: [
              if (!rgba) Positioned(left: 50 + shift, width: 60, height: 60, child: const ColoredBox(color: Color(0xffff0000))),
              ?layer,
            ])))));
        final result = (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
        final data = (await tester.runAsync(() => result.toByteData()))!;
        result.dispose();
        int pixel(int x, int y) => data.getUint32((y * 120 + x) * 4);
        for (final (y, color, mixed) in [(24, 0x00ff00ff, 0x807f00ff), (36, 0x0000ffff, 0x80007fff)]) {
          expect(pixel(58 + shift.toInt(), y), rgba ? color : 0xff0000ff);
          expect(pixel(74 + shift.toInt(), y), rgba ? mixed : 0xff0000ff);
          expect(pixel(92 + shift.toInt(), y), 0xff0000ff);
          expect(pixel(116, y), color);
        }
      }
    }
  });

  testWidgets('paused replay paints text in order and fades the loaded desk photo with the ink', (tester) async {
    final replay = InkReplay();
    final loaded = ValueNotifier(false);
    addTearDown(replay.dispose);
    addTearDown(loaded.dispose);
    final base = frame(0, 0xffffffff);
    final photo = EmbedFrame(id: 1, name: 'photo', assetId: 1, textStamp: 0, kind: EmbedKind.image, pageWidth: 0,
        rect: Float64List.fromList([30, 0, 60, 60]), fullLength: false, damaged: false, selected: false, seeThrough: false);
    final text = EmbedFrame(id: 2, name: 'filled', assetId: 0, textStamp: 1, kind: EmbedKind.text, pageWidth: 40,
        rect: Float64List.fromList([0, 0, 40, 60]), fullLength: false, damaged: false, selected: false,
        inkFrom: 0, seeThrough: true);
    final view = FrameOut(pinnedEmbeds: const [], floatingEmbeds: const [], tiles: const [], activeMesh: base.activeMesh,
      spaceKind: SpaceKind.pages, activePageIndex: 0, pageCount: 1, pages: [
        PageFrameOut(pinnedEmbeds: [photo, text], pageId: BigInt.one, pageNumber: 1,
          rectScreen: Float32List.fromList([0, 0, 60, 60]), paper: base.infinitePaper!, tiles: const [],
          activeMesh: base.activeMesh, hasOverflow: true),
      ], replay: [
        for (var i = 0; i < 2; i++)
          ReplayGroup(index: i, page: BigInt.one, revision: BigInt.from(i + 1), first: 0, members: BigInt.one,
              cardsBelow: i == 0 ? 1 : null, x: 0, y: 0, scale: 1),
      ]);
    ReplayStroke band(int count, int color, double top, double bottom) => ReplayStroke(
      start: BigInt.zero, end: BigInt.one, color: color, highlight: count > 0, count: count,
      points: Float32List.fromList([0, top, 99, top, 99, bottom, 0, bottom]), contours: Uint32List.fromList([4]),
    );
    final key = GlobalKey();
    final overlay = replay.layer(view, view, BigInt.from(20000), const Color(0xff000000), HighlighterOverlap.blend,
        (i, _) => i == 0 ? [band(2, 0xfff5c518, 14, 28), band(0, 0xff0000ff, 25, 36)] : [band(0, 0xff00ff00, 40, 46)],
        repaint: loaded, paintCard: (canvas, card, desk) {
      if (card == photo && loaded.value) {
        canvas.drawRect(const Rect.fromLTWH(30, 0, 60, 60), ui.Paint()..color = const Color(0xff1565c0));
      } else if (card == text) {
        canvas.drawRect(const Rect.fromLTWH(8, 0, 20, 60), ui.Paint()..color = const Color(0xffff0000));
      }
    });
    await tester.pumpWidget(Center(child: RepaintBoundary(key: key, child: SizedBox(width: 100, height: 60,
        child: Stack(alignment: Alignment.topLeft, children: [?overlay])))));
    Future<ByteData> pixels() async {
      final image = (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
      final data = (await tester.runAsync(() => image.toByteData()))!;
      image.dispose();
      return data;
    }
    expect((await pixels()).getUint32((50 * 100 + 70) * 4), 0);
    loaded.value = true;
    await tester.pump();
    final data = await pixels();
    int pixel(int x, int y) => data.getUint32((y * 100 + x) * 4);
    expect(pixel(15, 20), 0xff0000ff);
    expect(pixel(15, 30), 0xff0000ff);
    expect(pixel(15, 43), 0x00ff00ff);
    expect(pixel(4, 30), 0x0000ffff);
    for (final (channel, value) in [21, 101, 158, 255].indexed) {
      expect(data.getUint8((20 * 100 + 70) * 4 + channel), closeTo(value * .32, 2));
    }
    expect(pixel(70, 50) & 255, closeTo(82, 1));
  });

  testWidgets('interleaved permanent groups stay ordered with bounded repaint layers on take changes', (tester) async {
    final replay = InkReplay();
    addTearDown(replay.dispose);
    final view = frame(0, 0xffffffff);
    for (var i = 1; i < 128; i++) {
      view.replay!.add(ReplayGroup(index: i, page: BigInt.zero, revision: BigInt.one,
          first: 64 * i, members: BigInt.one, x: 0, y: 0, scale: 1));
    }
    final key = GlobalKey();
    var loads = 0;
    for (final take in [17, 18, 17]) {
      for (final sample in [1, 20]) {
        final layer = replay.layer(view, view, BigInt.from(sample), const Color(0xff123456), HighlighterOverlap.blend,
            (i, _) {
          loads++;
          return [ReplayStroke(start: BigInt.zero, end: BigInt.one, color: 0xffabcdef, highlight: false,
            count: i.isOdd == take.isOdd ? 0 : 2, points: Float32List.fromList([0, 0, 8, 0, 8, 8, 0, 8]),
            contours: Uint32List.fromList([4]))];
        }, take: BigInt.from(take));
        await tester.pumpWidget(Center(child: RepaintBoundary(key: key, child: SizedBox.square(dimension: 8,
            child: Stack(alignment: Alignment.topLeft, children: [?layer])))));
        final stack = tester.widget<Stack>(find.byKey(const ValueKey('ink-replay')));
        expect(stack.children.length, lessThanOrEqualTo(3));
        final image = (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
        final data = (await tester.runAsync(() => image.toByteData()))!;
        image.dispose();
        expect(data.getUint32((4 * 8 + 4) * 4), take.isOdd ? 0xabcdefff : 0x123456ff);
      }
    }
    expect(loads, 384);
  });

  testWidgets('overlapping opposite outlines cover the same pixels as separate fills', (tester) async {
    final replay = InkReplay();
    addTearDown(replay.dispose);
    final view = frame(0, 0xffffffff);
    const color = Color(0xff153083);
    final shapes = <List<double>>[
      [2.0, 8, 30, 8, 30, 16, 2, 16],
      [10.0, 3, 10, 25, 24, 25, 24, 3],
      [23, 9, 20, 12, 23, 15, 26, 12],
    ];
    Future<Uint8List> draw(int at) async {
      final key = GlobalKey();
      final layer = replay.layer(view, view, BigInt.from(at), color, HighlighterOverlap.blend, (_, _) => [
        for (final points in shapes) ReplayStroke(start: BigInt.zero, end: BigInt.one, color: color.toARGB32(),
          highlight: false, count: 2, points: Float32List.fromList(points), contours: Uint32List.fromList([4])),
        ReplayStroke(start: BigInt.from(50000), end: BigInt.from(50001), color: 0xff000000, highlight: false,
          count: 2, points: Float32List.fromList([50, 2, 52, 2, 52, 4, 50, 4]), contours: Uint32List.fromList([4])),
      ]);
      await tester.pumpWidget(Center(child: RepaintBoundary(key: key, child: SizedBox(width: 40, height: 30,
        child: Stack(alignment: Alignment.topLeft, children: [?layer])))));
      final image = (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
      final bytes = await tester.runAsync(() => image.toByteData());
      image.dispose();
      return bytes!.buffer.asUint8List();
    }

    final separate = await draw(25000);
    expect(separate[(10 * 40 + 14) * 4 + 3], 255);
    expect(await draw(80000), separate);
  });

  test('future, growing, held accent, normal and backward seek use samples', () {
    int at(int sample) => replayCount(48000, 96000, 101, sample);
    expect(at(47999), 0);
    expect(at(48000), 1);
    expect(at(72000), 51);
    expect(at(96000), 101);
    expect(at(112799), 101);
    expect(at(112800), -1);
    expect(at(60000), 26);
    expect(replayCount(200, 200, 3, 200), 3);
  });

  for (final dark in [false, true]) {
    testWidgets('active highlighter keeps its blend and edges on ${dark ? "dark" : "light"} paper', (tester) async {
      final replay = InkReplay();
      addTearDown(replay.dispose);
      final key = GlobalKey();
      const accent = Color(0xffe45b22);
      final paper = dark ? 0xff202335 : 0xffffffff;
      Future<Uint8List> pixels(int at, [double x = 0]) async {
        final view = frame(x, paper);
        final layer = replay.layer(view, view, BigInt.from(at), const Color(0xff264acc), HighlighterOverlap.blend, (_, _) => [
          ReplayStroke(start: BigInt.zero, end: BigInt.one, color: accent.toARGB32(), highlight: true, count: 2,
            points: Float32List.fromList([5, 5, 35, 5, 35, 25, 5, 25]), contours: Uint32List.fromList([4])),
        ]);
        await tester.pumpWidget(Center(child: RepaintBoundary(key: key, child: SizedBox(width: 40, height: 30,
          child: ColoredBox(color: Color(paper), child: Stack(textDirection: TextDirection.ltr, children: [
            Positioned(left: 15, width: 5, top: 0, bottom: 0, child: ColoredBox(color: dark ? const Color(0xffffffff) : const Color(0xff000000))),
            ?layer,
          ]))))));
        final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = boundary.toImageSync();
        final bytes = await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba));
        image.dispose();
        return bytes!.buffer.asUint8List();
      }

      final active = await pixels(1);
      expect(active, await pixels(20000));
      expect(active[(10 * 40 + 16) * 4], isNot(active[(10 * 40 + 10) * 4]));
      PictureLayer? picture() {
        final boundary = tester.renderObject<RenderRepaintBoundary>(find.descendant(
          of: find.byKey(const ValueKey('ink-replay')), matching: find.byType(RepaintBoundary)));
        return boundary.debugLayer!.firstChild as PictureLayer?;
      }
      final still = picture();
      expect(still, isNotNull);
      await pixels(21000);
      expect(picture(), same(still));
      final moved = await pixels(22000, 3);
      expect(picture(), same(still));
      expect(moved[(10 * 40 + 6) * 4], isNot(active[(10 * 40 + 6) * 4]));
      await pixels(-1, 3);
      expect(picture(), isNot(same(still)));
    });
  }
}
