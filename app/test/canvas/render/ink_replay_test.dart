import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/ink_replay.dart';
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
        final layer = replay.layer(view, view, BigInt.from(at), accent, HighlighterOverlap.blend, (_, _) => [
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
