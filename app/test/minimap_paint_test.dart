import 'dart:typed_data';

import 'package:canvelis/canvas/render/flutter_presenter.dart' show highlighterInk;
import 'package:canvelis/screens/minimap.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/scene.dart' show MinimapStroke;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

MinimapStroke line(int i, int color, {double x = 0.2, bool highlighter = false}) => MinimapStroke(
  points: Float32List.fromList([x, 0.1 * i + 0.2, x + 0.3, 0.1 * i + 0.25]),
  color: color, isHighlighter: highlighter, widthNorm: 0.01, group: i);

core.MinimapSnapshot snapshot(int rev, double left, {double strokeX = 0.2, List<MinimapStroke>? strokes}) =>
    core.MinimapSnapshot(
  rev: BigInt.from(rev),
  strokes: strokes ?? [for (var i = 0; i < 3; i++) line(i, 0xFF202020, x: strokeX)],
  pins: const [],
  vpLeft: left, vpTop: 0.3, vpRight: left + 0.3, vpBottom: 0.6,
  hasInk: true, canViewBack: false, pageRects: const [],
);

Future<void> show(WidgetTester tester, core.MinimapSnapshot snap) => tester.pumpWidget(MaterialApp(
  theme: CanvelisTheme.light(),
  home: Stack(children: [CanvasMinimapOverlay(
    viewportWidth: 1440, viewportHeight: 900, corner: Alignment.bottomRight, insets: EdgeInsets.zero,
    snapshot: snap, infinitePaperColor: 0xFFFFFFFF, expanded: false,
    onBeginNavigation: () {}, onJumpNormalized: (_, _) {}, onEndNavigation: () {}, onExpand: () {},
    onCollapse: () {}, onFitAll: () {}, onHome: () {}, onJumpBookmark: (_) {},
  )]),
));

Finder surface() => find.descendant(of: find.byKey(const ValueKey('minimap-surface')), matching: find.byType(CustomPaint));

void main() {
  testWidgets('runs of opaque minimap strokes in one color draw as one path, in order', (tester) async {
    const red = 0xFFD03030, blue = 0xFF3050D0, mark = 0xFFF5C518;
    await show(tester, snapshot(1, 0.1, strokes: [
      line(0, red), line(1, red), line(2, blue), line(3, red), line(4, red),
      line(5, mark, highlighter: true), line(6, red),
    ]));
    final ink = surface().last;
    expect(ink, paintsExactlyCountTimes(#drawPath, 5));
    expect(ink, paints
      ..path(color: const Color(red))
      ..path(color: const Color(blue))
      ..path(color: const Color(red))
      ..path(color: highlighterInk(mark))
      ..path(color: const Color(red)));
  });

  testWidgets('panning moves the minimap screen box and shifts the minimap ink without repainting it', (tester) async {
    PictureLayer? inkPicture() {
      final ink = tester.renderObjectList<RenderCustomPaint>(surface()).last;
      final boundary = ink.parent! as RenderRepaintBoundary;
      return boundary.debugLayer!.firstChild as PictureLayer?;
    }
    double inkOffset() => tester.widget<Transform>(find.descendant(
      of: find.byKey(const ValueKey('minimap-surface')), matching: find.byType(Transform))).transform.getTranslation().x;
    Future<List<int>> pixels() async {
      final boundary = tester.renderObjectList<RenderRepaintBoundary>(find.descendant(
        of: find.byKey(const ValueKey('minimap-surface')), matching: find.byType(RepaintBoundary))).first;
      final bytes = await tester.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData();
        image.dispose();
        return data!.buffer.asUint8List().toList();
      });
      return bytes!;
    }

    await show(tester, snapshot(1, 0.1));
    final first = inkPicture();
    final width = tester.getSize(find.byKey(const ValueKey('minimap-surface'))).width;
    expect(first, isNotNull);
    await show(tester, snapshot(2, 0.15));
    expect(identical(inkPicture(), first), isTrue, reason: 'same ink, moved screen box');
    expect(inkOffset(), 0);

    final step = 4 / width;
    await show(tester, snapshot(3, 0.15, strokeX: 0.2 + step));
    expect(identical(inkPicture(), first), isTrue, reason: 'shifted ink keeps its picture');
    expect(inkOffset(), closeTo(4, 1e-6));
    final shifted = await pixels();
    await tester.pumpWidget(const SizedBox());
    await show(tester, snapshot(3, 0.15, strokeX: 0.2 + step));
    expect(identical(inkPicture(), first), isFalse);
    expect(await pixels(), shifted, reason: 'shifting the layer draws what painting afresh draws');

    final fresh = inkPicture();
    await show(tester, snapshot(4, 0.15, strokes: [line(0, 0xFF202020), line(1, 0xFF202020, x: 0.3), line(2, 0xFF202020)]));
    expect(identical(inkPicture(), fresh), isFalse, reason: 'ink that changes shape repaints');
    expect(inkOffset(), 0);
  });
}
