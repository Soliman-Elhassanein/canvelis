import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart' show highlighterInk;
import 'package:canvelis/screens/minimap.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' show MinimapStroke;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

MinimapStroke line(int i, int color, {double x = 0.2, bool highlighter = false}) => MinimapStroke(
  points: Float32List.fromList([x, 0.1 * i + 0.2, x + 0.3, 0.1 * i + 0.25]),
  color: color, isFill: false, isHighlighter: highlighter, widthNorm: 0.01, group: i);

core.MinimapSnapshot snapshot(int rev, double left, {double strokeX = 0.2, List<MinimapStroke>? strokes}) =>
    core.MinimapSnapshot(
  rev: BigInt.from(rev),
  strokes: strokes ?? [for (var i = 0; i < 3; i++) line(i, 0xFF202020, x: strokeX)],
  pins: const [],
  vpLeft: left, vpTop: 0.3, vpRight: left + 0.3, vpBottom: 0.6,
  hasInk: true, canViewBack: false, pageRects: const [],
);

Future<void> show(WidgetTester tester, core.MinimapSnapshot snap, {int paper = 0xFFFFFFFF, VoidCallback? begin}) => tester.pumpWidget(MaterialApp(
  theme: CanvelisTheme.light(),
  home: Stack(children: [CanvasMinimapOverlay(
    viewportWidth: 1440, viewportHeight: 900, corner: Alignment.bottomRight, insets: EdgeInsets.zero,
    snapshot: snap, infinitePaperColor: paper, expanded: false,
    onBeginNavigation: begin ?? () {}, onJumpNormalized: (_, _) {}, onEndNavigation: () {}, onExpand: () {},
    onCollapse: () {}, onFitAll: () {}, onHome: () {}, onJumpBookmark: (_) {},
  )]),
));

Finder surface() => find.descendant(of: find.byKey(const ValueKey('minimap-surface')), matching: find.byType(CustomPaint));

void main() {
  setUpAll(() => RustLib.init());

  testWidgets('minimap ignores side buttons and releases a cancelled pen', (tester) async {
    var starts = 0;
    await show(tester, snapshot(1, 0.2), begin: () => starts++);
    final at = tester.getCenter(find.byKey(const ValueKey('minimap-surface')));
    await tester.tapAt(at, kind: PointerDeviceKind.stylus, buttons: kPrimaryStylusButton);
    expect(starts, 0);
    final pen = await tester.startGesture(at, kind: PointerDeviceKind.invertedStylus);
    await pen.cancel();
    await tester.tapAt(at, kind: PointerDeviceKind.stylus);
    expect(starts, 2);
    await tester.pumpAndSettle();
  });

  Future<ByteData> inkPixels(WidgetTester tester) async {
    final ink = tester.renderObjectList<RenderCustomPaint>(surface()).last;
    final recorder = ui.PictureRecorder();
    const size = Size(200, 160);
    ink.painter!.paint(Canvas(recorder), size);
    final picture = recorder.endRecording();
    final data = await tester.runAsync(() async {
      final image = await picture.toImage(200, 160);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      image.dispose();
      return bytes!;
    });
    picture.dispose();
    return data!;
  }

  testWidgets('dark paper scales the original opacity of a minimap highlight', (tester) async {
    final mark = MinimapStroke(points: Float32List.fromList([0.5, 0.5]), color: 0x80ffffff,
        isFill: false, isHighlighter: true, widthNorm: 0.1, group: 0);
    await show(tester, snapshot(1, 0.1, strokes: [mark]), paper: 0xff101010);
    final data = await inkPixels(tester);
    expect(data.getUint8((80 * 200 + 100) * 4 + 3), 48);
  });

  testWidgets('minimap ink preserves pen and highlighter colors in stroke order', (tester) async {
    const red = 0xFFD03030, blue = 0xFF3050D0, mark = 0xFFF5C518;
    await show(tester, snapshot(1, 0.1, strokes: [
      line(0, red), line(1, red), line(2, blue), line(3, red), line(4, red),
      line(5, mark, highlighter: true), line(6, red),
    ]));
    final data = await inkPixels(tester);
    for (final (i, color) in [red, red, blue, red, red, highlighterInk(mark).toARGB32(), red].indexed) {
      final offset = ((36 + i * 16) * 200 + 70) * 4;
      expect(data.getUint32(offset) >>> 8, color & 0xffffff);
      expect(data.getUint8(offset + 3), greaterThan(180));
    }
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

  testWidgets('zooming scales minimap ink without repainting and refines to exact pixels on settle', (tester) async {
    PictureLayer? inkPicture() {
      final ink = tester.renderObjectList<RenderCustomPaint>(surface()).last;
      final boundary = ink.parent! as RenderRepaintBoundary;
      return boundary.debugLayer!.firstChild as PictureLayer?;
    }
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

    core.MinimapSnapshot scaledSnapshot(int rev, double scale, double dx, double dy) {
      final base = snapshot(1, 0.2);
      return core.MinimapSnapshot(
        rev: BigInt.from(rev),
        strokes: [
          for (final s in base.strokes)
            MinimapStroke(
              points: Float32List.fromList([
                for (var i = 0; i < s.points.length; i += 2) ...[
                  s.points[i] * scale + dx,
                  s.points[i + 1] * scale + dy,
                ],
              ]),
              color: s.color,
              isFill: s.isFill, isHighlighter: s.isHighlighter,
              widthNorm: s.widthNorm * scale,
              group: s.group,
            ),
        ],
        pins: const [],
        vpLeft: 0.25,
        vpTop: 0.32,
        vpRight: 0.50,
        vpBottom: 0.58,
        hasInk: true,
        canViewBack: false,
        pageRects: const [],
      );
    }

    await show(tester, scaledSnapshot(1, 1.0, 0.0, 0.0));
    final first = inkPicture();
    expect(first, isNotNull);

    final zoomed = scaledSnapshot(2, 1.08, -0.02, -0.01);
    await show(tester, zoomed);
    expect(identical(inkPicture(), first), isTrue, reason: 'uniform zoom reuses minimap ink picture');

    await tester.pump(const Duration(milliseconds: 200));
    expect(identical(inkPicture(), first), isFalse, reason: 'settle refines scaled minimap ink');
    final settledPixels = await pixels();

    await tester.pumpWidget(const SizedBox());
    await show(tester, zoomed);
    expect(await pixels(), settledPixels, reason: 'settled minimap matches fresh reference pixels');

    final afterRef = inkPicture();
    await show(tester, scaledSnapshot(3, 2.5, -0.3, -0.2));
    expect(identical(inkPicture(), afterRef), isFalse, reason: 'scale outside safe band repaints immediately');
  });

  testWidgets('MinimapSnapshots.takeUpdate reuses ink layer without repainting and updates exact viewport box', (tester) async {
    PictureLayer? inkPicture() {
      final ink = tester.renderObjectList<RenderCustomPaint>(surface()).last;
      final boundary = ink.parent! as RenderRepaintBoundary;
      return boundary.debugLayer!.firstChild as PictureLayer?;
    }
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

    final cache = MinimapSnapshots();
    final base = snapshot(1, 0.2);
    final s1 = cache.takeUpdate((1, 1.4), (known) {
      expect(known, BigInt.zero);
      return core.MinimapUpdate(
        rev: BigInt.one,
        inkRev: BigInt.from(7),
        vpLeft: base.vpLeft,
        vpTop: base.vpTop,
        vpRight: base.vpRight,
        vpBottom: base.vpBottom,
        canViewBack: false,
        inkScale: 1.0,
        inkDx: 0.0,
        inkDy: 0.0,
        snapshot: base,
      );
    });
    await show(tester, s1);
    final firstInk = inkPicture();
    expect(firstInk, isNotNull);

    final s2 = cache.takeUpdate((2, 1.4), (known) {
      expect(known, BigInt.from(7));
      return core.MinimapUpdate(
        rev: BigInt.two,
        inkRev: BigInt.from(7),
        vpLeft: 0.35,
        vpTop: 0.40,
        vpRight: 0.55,
        vpBottom: 0.62,
        canViewBack: true,
        inkScale: 1.0,
        inkDx: 0.0,
        inkDy: 0.0,
        snapshot: null,
      );
    });
    expect(identical(s2.strokes, s1.strokes), isTrue);
    await show(tester, s2);
    expect(identical(inkPicture(), firstInk), isTrue, reason: 'viewport-only minimap update reuses ink picture in O(1)');
    final reusedPixels = await pixels();

    await tester.pumpWidget(const SizedBox());
    await show(tester, core.MinimapSnapshot(
      rev: BigInt.from(99),
      strokes: base.strokes,
      pins: base.pins,
      vpLeft: 0.35,
      vpTop: 0.40,
      vpRight: 0.55,
      vpBottom: 0.62,
      hasInk: true,
      canViewBack: true,
      pageRects: base.pageRects,
    ));
    expect(await pixels(), reusedPixels, reason: 'reused minimap pixels match fresh reference pixel-for-pixel');
  });

  testWidgets('fixed-radius pins, fixed page borders, and clamped widths stay accurate while scaling before settle', (tester) async {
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
    PictureLayer? inkPicture() {
      final ink = tester.renderObjectList<RenderCustomPaint>(surface()).last;
      final boundary = ink.parent! as RenderRepaintBoundary;
      return boundary.debugLayer!.firstChild as PictureLayer?;
    }

    Future<void> showPages(core.MinimapSnapshot snap) async {
      await tester.pumpWidget(MaterialApp(
        home: Stack(children: [
          CanvasMinimapOverlay(
            viewportWidth: 1000,
            viewportHeight: 700,
            corner: Alignment.bottomLeft,
            insets: EdgeInsets.zero,
            snapshot: snap,
            infinitePaperColor: null,
            expanded: false,
            onBeginNavigation: () {},
            onJumpNormalized: (_, _) {},
            onEndNavigation: () {},
            onExpand: () {},
            onCollapse: () {},
            onFitAll: () {},
            onHome: () {},
            onJumpBookmark: (_) {},
          ),
        ]),
      ));
    }

    core.MinimapSnapshot pageSnap(int rev, double scale, double dx, double dy) => core.MinimapSnapshot(
      rev: BigInt.from(rev),
      strokes: [
        MinimapStroke(
          points: Float32List.fromList([
            0.25 * scale + dx, 0.30 * scale + dy,
            0.65 * scale + dx, 0.55 * scale + dy,
          ]),
          color: 0xff111111,
          isFill: false, isHighlighter: false,
          widthNorm: 0.001 * scale,
          group: 1,
        ),
      ],
      pins: [
        core.MinimapPin(bookmarkIndex: 0, name: 'A', nx: 0.45 * scale + dx, ny: 0.42 * scale + dy),
      ],
      vpLeft: 0.2,
      vpTop: 0.2,
      vpRight: 0.6,
      vpBottom: 0.6,
      hasInk: true,
      canViewBack: false,
      pageRects: [
        core.MinimapPageRect(
          left: 0.15 * scale + dx,
          top: 0.15 * scale + dy,
          right: 0.75 * scale + dx,
          bottom: 0.75 * scale + dy,
          paperColor: 0xffffffff,
        ),
      ],
    );

    await showPages(pageSnap(1, 1.0, 0.0, 0.0));
    final baseInk = inkPicture();
    expect(baseInk, isNotNull);

    final moving = pageSnap(2, 1.08, -0.02, -0.02);
    await showPages(moving);
    expect(identical(inkPicture(), baseInk), isTrue, reason: '1.08x zoom reuses ink layer while moving');
    final movingPixels = await pixels();

    await tester.pumpWidget(const SizedBox());
    await showPages(moving);
    final refPixels = await pixels();

    var diff = 0;
    final total = movingPixels.length ~/ 4;
    for (var i = 0; i < movingPixels.length; i += 4) {
      final dr = (movingPixels[i] - refPixels[i]).abs();
      final dg = (movingPixels[i + 1] - refPixels[i + 1]).abs();
      final db = (movingPixels[i + 2] - refPixels[i + 2]).abs();
      if (dr > 24 || dg > 24 || db > 24) diff++;
    }
    expect(diff / total, lessThan(0.015),
        reason: 'while moving at 1.08x, pins, page borders, and clamped widths stay within 1.5% of fresh reference ($diff/$total)');

    final refInk = inkPicture();
    await showPages(pageSnap(3, 1.4, -0.1, -0.1));
    expect(identical(inkPicture(), refInk), isFalse, reason: '1.4x exceeds [0.8, 1.25] and repaints immediately');
  });

  testWidgets('MinimapSnapshots.takeUpdate applies absolute transform from base without drift and preserves transform on mount', (tester) async {
    final cache = MinimapSnapshots();
    final base = core.MinimapSnapshot(
      rev: BigInt.one,
      strokes: [
        MinimapStroke(
          points: Float32List.fromList([0.2, 0.2, 0.5, 0.5]),
          color: 0xff111111,
          isFill: false, isHighlighter: false,
          widthNorm: 0.004,
          group: 1,
        ),
      ],
      pins: const [core.MinimapPin(bookmarkIndex: 0, name: 'Pin0', nx: 0.3, ny: 0.4)],
      vpLeft: 0.2,
      vpTop: 0.2,
      vpRight: 0.5,
      vpBottom: 0.5,
      hasInk: true,
      canViewBack: false,
      pageRects: const [
        core.MinimapPageRect(left: 0.2, top: 0.2, right: 0.6, bottom: 0.6, paperColor: 0xffffffff),
      ],
    );

    cache.takeUpdate(1, (_) => core.MinimapUpdate(
      rev: BigInt.one, inkRev: BigInt.from(10),
      vpLeft: 0.2, vpTop: 0.2, vpRight: 0.5, vpBottom: 0.5,
      canViewBack: false, inkScale: 1.0, inkDx: 0.0, inkDy: 0.0, snapshot: base,
    ));

    final s1 = cache.takeUpdate(2, (_) => core.MinimapUpdate(
      rev: BigInt.two, inkRev: BigInt.from(10),
      vpLeft: 0.3, vpTop: 0.2, vpRight: 0.6, vpBottom: 0.5,
      canViewBack: false, inkScale: 1.0, inkDx: 0.1, inkDy: 0.0, snapshot: null,
    ));
    expect(s1.pins.first.nx, closeTo(0.4, 1e-5));
    expect(s1.pageRects.first.left, closeTo(0.3, 1e-5));

    final s2 = cache.takeUpdate(3, (_) => core.MinimapUpdate(
      rev: BigInt.from(3), inkRev: BigInt.from(10),
      vpLeft: 0.4, vpTop: 0.2, vpRight: 0.7, vpBottom: 0.5,
      canViewBack: false, inkScale: 1.0, inkDx: 0.2, inkDy: 0.0, snapshot: null,
    ));
    expect(s2.pins.first.nx, closeTo(0.5, 1e-5), reason: 'consecutive absolute offset must not accumulate drift');
    expect(s2.pageRects.first.left, closeTo(0.4, 1e-5));

    final s3 = cache.takeUpdate(4, (_) => core.MinimapUpdate(
      rev: BigInt.from(4), inkRev: BigInt.from(10),
      vpLeft: 0.2, vpTop: 0.2, vpRight: 0.5, vpBottom: 0.5,
      canViewBack: false, inkScale: 1.1, inkDx: -0.05, inkDy: 0.02, snapshot: null,
    ));
    expect(s3.pins.first.nx, closeTo(0.3 * 1.1 - 0.05, 1e-5));
    expect(s3.pins.first.ny, closeTo(0.4 * 1.1 + 0.02, 1e-5));

    final s4 = cache.takeUpdate(5, (_) => core.MinimapUpdate(
      rev: BigInt.from(5), inkRev: BigInt.from(10),
      vpLeft: 0.2, vpTop: 0.2, vpRight: 0.5, vpBottom: 0.5,
      canViewBack: false, inkScale: 1.0, inkDx: 0.0, inkDy: 0.0, snapshot: null,
    ));
    expect(s4.pins.first.nx, closeTo(0.3, 1e-5), reason: 'identity restores exact base pin coordinate');
    expect(s4.pins.first.ny, closeTo(0.4, 1e-5));
    expect(s4.pageRects.first.left, closeTo(0.2, 1e-5));

    await tester.pumpWidget(MaterialApp(
      home: Stack(children: [
        CanvasMinimapOverlay(
          viewportWidth: 1000,
          viewportHeight: 700,
          corner: Alignment.bottomLeft,
          insets: EdgeInsets.zero,
          snapshot: s2,
          inkScale: 1.0,
          inkDx: 0.2,
          inkDy: 0.0,
          infinitePaperColor: 0xffffffff,
          expanded: false,
          onBeginNavigation: () {},
          onJumpNormalized: (_, _) {},
          onEndNavigation: () {},
          onExpand: () {},
          onCollapse: () {},
          onFitAll: () {},
          onHome: () {},
          onJumpBookmark: (_) {},
        ),
      ]),
    ));
    final transform = tester.widget<Transform>(find.descendant(
      of: find.byKey(const ValueKey('minimap-surface')),
      matching: find.byType(Transform),
    ));
    final tx = transform.transform.getTranslation().x;
    expect(tx, closeTo(0.2 * CanvasMinimapOverlay.desktopCardSize.width, 1.0),
        reason: 'newly mounted overlay preserves non-identity ink transform');

    int? jumped;
    await tester.pumpWidget(MaterialApp(
      home: Stack(children: [
        CanvasMinimapOverlay(
          viewportWidth: 1000,
          viewportHeight: 700,
          corner: Alignment.bottomLeft,
          insets: EdgeInsets.zero,
          snapshot: s2,
          inkScale: 1.0,
          inkDx: 0.2,
          inkDy: 0.0,
          infinitePaperColor: 0xffffffff,
          expanded: true,
          onBeginNavigation: () {},
          onJumpNormalized: (_, _) {},
          onEndNavigation: () {},
          onExpand: () {},
          onCollapse: () {},
          onFitAll: () {},
          onHome: () {},
          onJumpBookmark: (i) => jumped = i,
        ),
      ]),
    ));
    await tester.tap(find.text('Pin0'));
    expect(jumped, 0, reason: 'expanded bookmark pin hit target works after consecutive absolute updates');
  });
}
