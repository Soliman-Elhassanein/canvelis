import 'dart:math' as math;
import 'dart:typed_data';

import 'package:canvelis/main.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/screens/new_canvas_screen.dart';
import 'package:canvelis/screens/zoom_range_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

core.ZoomGaugeOut _gauge(double current, {double? min, double? max, List<double> flags = const []}) =>
    core.ZoomGaugeOut(currentLog10: current, minLog10: min, maxLog10: max, atMin: false,
      bookmarkLog10: Float64List.fromList(flags));

Future<List<Object>> _pump(
  WidgetTester tester, {
  int? pages,
  int active = 0,
  core.ZoomGaugeOut? gauge,
  Size size = const Size(800, 700),
  String readout = '4.2×',
  bool zoomLocked = false,
  ThemeData? theme,
  void Function(double log10, {required bool recordHistory})? onZoomToLog10,
}) async {
  final calls = <Object>[];
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: theme ?? CanvelisTheme.light(),
    home: Scaffold(body: Align(
      alignment: Alignment.centerRight,
      child: DepthGauge(
        height: 460,
        readout: readout,
        gauge: gauge ?? _gauge(0.62, flags: [0.2, 6.0]),
        bookmarkNames: const ['Near', 'Deep'],
        pageCount: pages,
        activePage: active,
        canViewBack: false,
        minimapOpen: true,
        zoomLocked: zoomLocked,
        onJumpBookmark: (i) => calls.add('flag $i'),
        onPage: (p) => calls.add(p),
        onPageMarker: () => calls.add('marker'),
        onAddBookmark: () => calls.add('add'),
        onToggleMinimap: () => calls.add('minimap'),
        onZoomToLog10: onZoomToLog10,
        onAction: calls.add,
      ),
    )),
  ));
  return calls;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('tick labels use the readout notation', () {
    expect(DepthGauge.tickLabel(-1), '1/10×');
    expect(DepthGauge.tickLabel(-2), '1/100×');
    expect(DepthGauge.tickLabel(-3), '1×10⁻³');
    expect(DepthGauge.tickLabel(-4000), '1×10⁻⁴⁰⁰⁰');
    expect(DepthGauge.tickLabel(0), '1×');
    expect(DepthGauge.tickLabel(1.2041), '16×');
    expect(DepthGauge.tickLabel(6), '1×10⁶');
    expect(DepthGauge.tickLabel(100), '1×10¹⁰⁰');
  });

  test('the scale spans the real limits, or grows to cover depth and flags with Infinite zoom', () {
    expect(DepthGauge.range(_gauge(0, min: -1, max: 1.2)), (-1.0, 1.2));
    final (lo, hi) = DepthGauge.range(_gauge(40, flags: [-2, 60]));
    expect(lo, -2);
    expect(hi, 61);
    expect(DepthGauge.ticks(lo, hi).length, lessThanOrEqualTo(7));
  });

  test('ticks stay visible and well-spaced across repeated zooming and narrow ranges', () {
    for (final current in [6.0, -2.0, -10.0, -4816.48, 5000.0, 0.0]) {
      final (lo, hi) = DepthGauge.range(_gauge(current));
      final list = DepthGauge.ticks(lo, hi);
      expect(list.length, inInclusiveRange(2, 7), reason: 'at zoom log10=$current');
      for (var i = 0; i < list.length; i++) {
        expect(list[i], inInclusiveRange(lo - 1e-9, hi + 1e-9));
        if (i > 0) expect(list[i], greaterThan(list[i - 1]));
      }
    }

    final narrow = DepthGauge.ticks(0.2, 1.0);
    expect(narrow, [0.2, 0.4, 0.6, 0.8, 1.0]);

    final extremePos = DepthGauge.ticks(-1.0, 5001.0);
    expect(extremePos.length, inInclusiveRange(2, 7));
    expect(extremePos.last, greaterThanOrEqualTo(4000));

    final compact = DepthGauge.ticks(-4816.48, 1.2041, maxTicks: 3);
    expect(compact.length, inInclusiveRange(2, 3));

    expect(DepthGauge.ticks(1.0, 1.0), [1.0]);
    expect(DepthGauge.ticks(double.nan, 1.0), [0.0]);
  });

  test('page numbers: all up to 12, else 12 that include the current page', () {
    expect(DepthGauge.visiblePages(7, 3), [0, 1, 2, 3, 4, 5, 6]);
    final many = DepthGauge.visiblePages(40, 17);
    expect(many.length, lessThanOrEqualTo(12));
    expect(many, containsAll([0, 17, 39]));
  });

  testWidgets('flags jump to their bookmark and the marker shows the zoom', (tester) async {
    final calls = await _pump(tester);
    expect(find.byKey(const ValueKey('depth-gauge')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('gauge-flag-1')));
    expect(calls, ['flag 1']);
    await tester.tap(find.byKey(const ValueKey('gauge-add-flag')));
    await tester.tap(find.byKey(const ValueKey('gauge-minimap-handle')));
    expect(calls, ['flag 1', 'add', 'minimap']);
  });

  testWidgets('zoom-out labels fit phone, tablet and desktop widths', (tester) async {
    for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1440, 900)]) {
      await _pump(tester, size: size, gauge: _gauge(-4816.48), readout: '3.3×10⁻⁴⁸¹⁷');
      final oneX = find.text('1×');
      final neg1k = find.text('-1000');
      final neg4k = find.text('-4000');
      expect(oneX, findsOneWidget);
      expect(neg1k, findsOneWidget);
      expect(neg4k, findsOneWidget);
      expect(find.text('-4817'), findsOneWidget);
      final rects = [
        tester.getRect(oneX),
        tester.getRect(neg1k),
        tester.getRect(find.text('-2000')),
        tester.getRect(find.text('-3000')),
        tester.getRect(neg4k),
      ];
      for (var i = 1; i < rects.length; i++) {
        expect(rects[i - 1].bottom, lessThanOrEqualTo(rects[i].top));
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('compact and zero-span gauges keep ticks clean without overlapping or throwing', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 700);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(body: Column(children: [
        DepthGauge(
          height: 228,
          readout: '1×10⁻⁴⁰⁰⁰',
          gauge: _gauge(-4000.0),
          bookmarkNames: const [],
          pageCount: null,
          activePage: 0,
          canViewBack: false,
          minimapOpen: false,
          zoomLocked: false,
          onJumpBookmark: (_) {},
          onPage: (_) {},
          onPageMarker: () {},
          onAddBookmark: () {},
          onToggleMinimap: () {},
          onAction: (_) {},
        ),
        DepthGauge(
          height: 260,
          readout: '1×',
          gauge: _gauge(0.0, min: 0.0, max: 0.0),
          bookmarkNames: const [],
          pageCount: null,
          activePage: 0,
          canViewBack: false,
          minimapOpen: false,
          zoomLocked: false,
          onJumpBookmark: (_) {},
          onPage: (_) {},
          onPageMarker: () {},
          onAddBookmark: () {},
          onToggleMinimap: () {},
          onAction: (_) {},
        ),
      ])),
    ));
    expect(find.text('1×'), findsNWidgets(3));
    expect(find.text('-2000'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('on Pages the marker reads current / N, numbers jump, and dragging steps pages', (tester) async {
    final calls = await _pump(tester, pages: 40, active: 4);
    expect(find.text('5 / 40'), findsOneWidget);
    expect(find.byKey(const ValueKey('page-indicator-pill')), findsOneWidget);
    expect(tester.getSize(find.byKey(const ValueKey('page-indicator-pill'))).height, greaterThanOrEqualTo(48));
    await tester.tap(find.text('40'));
    expect(calls.last, 39);
    final scale = tester.getRect(find.byKey(const ValueKey('depth-gauge')));
    await tester.dragFrom(Offset(scale.center.dx, scale.top + 60), const Offset(0, 200));
    expect(calls.whereType<int>().length, greaterThan(1));
    await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
    expect(calls.last, 'marker');
  });

  test('zoom range parser, validator, and CanvasSetupDefaults clamp invalid limits', () {
    expect(parseZoomInput('1/10'), closeTo(0.1, 1e-9));
    expect(parseZoomInput(' 1 / 2 × '), closeTo(0.5, 1e-9));
    expect(parseZoomInput('16x'), closeTo(16.0, 1e-9));
    expect(parseZoomInput('0'), isNull);
    expect(parseZoomInput('-2'), isNull);
    expect(parseZoomInput('abc'), isNull);

    expect(formatZoomInput(0.1), '1/10');
    expect(formatZoomInput(0.5), '1/2');
    expect(formatZoomInput(1.0), '1');
    expect(formatZoomInput(4.0), '4');
    expect(formatZoomInput(16.0), '16');
    expect(formatZoomRangeSummary(0.5, 4.0), '1/2× to 4×');

    expect(validateZoomRange('1/2', '4').error, isNull);
    expect(validateZoomRange('1/20', '4').error, isNotNull);
    expect(validateZoomRange('1/2', '20').error, isNotNull);
    expect(validateZoomRange('4', '1/2').error, isNotNull);
    expect(validateZoomRange('2', '2').error, isNotNull);

    final bad = CanvasSetupDefaults.fromJson({'zoomMinMag': 0.01, 'zoomMaxMag': 99.0});
    expect(bad.zoomMinMag, 0.1);
    expect(bad.zoomMaxMag, 16.0);
    final inverted = CanvasSetupDefaults.fromJson({'zoomMinMag': 8.0, 'zoomMaxMag': 2.0});
    expect(inverted.zoomMinMag, 0.1);
    expect(inverted.zoomMaxMag, 16.0);
    final good = CanvasSetupDefaults.fromJson({'zoomMinMag': 0.5, 'zoomMaxMag': 4.0});
    expect(good.zoomMinMag, 0.5);
    expect(good.zoomMaxMag, 4.0);
  });

  testWidgets('zoom gauge drag and tap stay inside endpoints, respect lock, and show out-of-range markers',
      (tester) async {
    final lo = math.log(0.5) / math.ln10;
    final hi = math.log(4.0) / math.ln10;
    final zoomCalls = <(double, bool)>[];

    await _pump(
      tester,
      gauge: _gauge(0.0, min: lo, max: hi, flags: [0.0]),
      readout: '1×',
      onZoomToLog10: (v, {required recordHistory}) => zoomCalls.add((v, recordHistory)),
    );

    expect(find.text('1/2×'), findsOneWidget);
    expect(find.text('4×'), findsOneWidget);

    final track = tester.getRect(find.byKey(const ValueKey('zoom-gauge-track')));
    await tester.tapAt(Offset(track.center.dx, track.top + 8));
    await tester.pump();
    expect(zoomCalls, hasLength(1));
    expect(zoomCalls.last.$1, inInclusiveRange(lo, hi));
    expect(zoomCalls.last.$1, greaterThan(0.4));
    expect(zoomCalls.last.$2, isTrue);

    zoomCalls.clear();
    final pill = tester.getRect(find.byKey(const ValueKey('zoom-indicator-pill')));
    await tester.dragFrom(pill.center, const Offset(0, 120));
    await tester.pump();
    expect(zoomCalls.length, greaterThanOrEqualTo(2));
    expect(zoomCalls.where((c) => c.$2).length, 1);
    for (final (v, _) in zoomCalls) {
      expect(v, inInclusiveRange(lo, hi));
    }

    zoomCalls.clear();
    await _pump(
      tester,
      gauge: _gauge(0.0, min: lo, max: hi),
      readout: '1×',
      zoomLocked: true,
      onZoomToLog10: (v, {required recordHistory}) => zoomCalls.add((v, recordHistory)),
    );
    await tester.dragFrom(
      tester.getRect(find.byKey(const ValueKey('zoom-indicator-pill'))).center,
      const Offset(0, -100),
    );
    expect(zoomCalls, isEmpty);

    for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1440, 900)]) {
      for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
        await _pump(
          tester,
          size: size,
          theme: theme,
          gauge: _gauge(math.log(16.0) / math.ln10, min: lo, max: hi),
          readout: '16×',
        );
        expect(find.text('▲ '), findsOneWidget);
        expect(find.text('16×'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await _pump(
          tester,
          size: size,
          theme: theme,
          gauge: _gauge(-1.0, min: lo, max: hi),
          readout: '1/10×',
        );
        expect(find.text('▼ '), findsOneWidget);
        expect(find.text('1/10×'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('New canvas setup validates and saves limited zoom min/max bounds', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(tester.view.reset);

    NewCanvasResult? result;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () async {
              result = await showNewCanvasScreen(
                context: context,
                settings: const DeviceSettings(
                  setupDefaults: CanvasSetupDefaults(spaceKind: core.SpaceKind.infinite, infiniteZoom: false),
                ),
                viewportWidth: 1180,
              );
            },
            child: const Text('Open setup'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open setup'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('setup-zoom-min')), findsOneWidget);
    expect(find.byKey(const ValueKey('setup-zoom-max')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('setup-zoom-min')));
    await tester.enterText(find.byKey(const ValueKey('setup-zoom-min')), '1/20');
    await tester.pump();
    expect(find.byKey(const ValueKey('setup-zoom-error')), findsOneWidget);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('setup-create-button'))).onPressed, isNull);

    await tester.ensureVisible(find.byKey(const ValueKey('setup-zoom-reset')));
    await tester.tap(find.byKey(const ValueKey('setup-zoom-reset')));
    await tester.pump();
    expect(find.byKey(const ValueKey('setup-zoom-error')), findsNothing);

    await tester.ensureVisible(find.byKey(const ValueKey('setup-zoom-min')));
    await tester.enterText(find.byKey(const ValueKey('setup-zoom-min')), '1/2');
    await tester.enterText(find.byKey(const ValueKey('setup-zoom-max')), '4');
    await tester.pump();
    expect(find.byKey(const ValueKey('setup-zoom-error')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.config.zoomMinMag, closeTo(0.5, 1e-6));
    expect(result!.config.zoomMaxMag, closeTo(4.0, 1e-6));
    expect(result!.updatedDefaults.zoomMinMag, closeTo(0.5, 1e-6));
    expect(result!.updatedDefaults.zoomMaxMag, closeTo(4.0, 1e-6));
  });

  testWidgets('live canvas supports gauge drag, custom range edits, and element-driven infinite bounds',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(tester.view.reset);

    core.newConfiguredCanvas(
      config: core.NewCanvasConfig(
        spaceKind: core.SpaceKind.infinite,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: false,
        zoomMinMag: 0.5,
        zoomMaxMag: 4.0,
        defaultPaper: const core.PaperSpecOut(
          pattern: core.PaperPattern.blank,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.grid,
          spacingMm: 8.0,
          marginEnabled: false,
          marginMm: 25.0,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        cover: const core.CoverSpecOut(hasCover: false, showTitle: false),
        assets: const [],
      ),
    );

    final backs = <int>[];
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        title: 'Zoomed',
        onBack: () => backs.add(1),
      ),
    ));
    await tester.pump();

    expect(find.text('1/2×'), findsOneWidget);
    expect(find.text('4×'), findsOneWidget);

    final track = tester.getRect(find.byKey(const ValueKey('zoom-gauge-track')));
    await tester.dragFrom(track.center, Offset(0, -track.height * 0.45));
    await tester.pump();
    expect(math.pow(10, core.zoomGauge().currentLog10), greaterThan(2.5));
    expect(math.pow(10, core.zoomGauge().currentLog10), lessThanOrEqualTo(4.01));

    await tester.tap(find.byKey(const ValueKey('gauge-menu')));
    await tester.pump();
    await tester.tap(find.text('Zoom in'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('gauge-menu')));
    await tester.pump();
    await tester.tap(find.text('Zoom in'));
    await tester.pump();
    expect(math.pow(10, core.zoomGauge().currentLog10), greaterThan(4.01));
    expect(find.text('▲ '), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('inspector-button')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('canvas-zoom-min')));
    expect(find.byKey(const ValueKey('canvas-zoom-min')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('canvas-zoom-min')), '1/4');
    await tester.enterText(find.byKey(const ValueKey('canvas-zoom-max')), '8');
    await tester.ensureVisible(find.byKey(const ValueKey('canvas-zoom-apply')));
    await tester.tap(find.byKey(const ValueKey('canvas-zoom-apply')));
    await tester.pump();
    expect(core.canvasSpaceInfo().zoomMinMag, closeTo(0.25, 1e-6));
    expect(core.canvasSpaceInfo().zoomMaxMag, closeTo(8.0, 1e-6));
    expect(find.text('1/4×'), findsOneWidget);
    expect(find.text('8×'), findsOneWidget);

    await tester.tap(find.text('Paper'));
    await tester.pump();
    expect(find.text('1/4× to 8×'), findsOneWidget);

    expect(core.setZoomLog10(targetLog10: math.log(0.25) / math.ln10, keepHistory: false), isTrue);
    final p1 = await tester.startGesture(const Offset(360, 380), kind: PointerDeviceKind.touch, pointer: 41);
    final p2 = await tester.startGesture(const Offset(660, 380), kind: PointerDeviceKind.touch, pointer: 42);
    for (var i = 0; i < 6; i++) {
      await p1.moveBy(const Offset(24, 0));
      await p2.moveBy(const Offset(-24, 0));
      await tester.pump();
    }
    expect(find.byKey(const ValueKey('pinch-exit-indicator')), findsNothing,
      reason: 'narrowed gauge min 1/4x must not trigger pinch exit');
    await p1.up();
    await p2.up();
    await tester.pump();
    expect(backs, isEmpty);

    core.newConfiguredCanvas(
      config: const core.NewCanvasConfig(
        spaceKind: core.SpaceKind.infinite,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: true,
        defaultPaper: core.PaperSpecOut(
          pattern: core.PaperPattern.blank,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.grid,
          spacingMm: 8.0,
          marginEnabled: false,
          marginMm: 25.0,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        cover: core.CoverSpecOut(hasCover: false, showTitle: false),
        assets: [],
      ),
    );
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(title: 'Deep'),
    ));
    await tester.pump();

    Future<void> drawStroke() async {
      final stroke = await tester.startGesture(const Offset(450, 380), kind: PointerDeviceKind.mouse, pointer: 50);
      await stroke.moveTo(const Offset(550, 380));
      await stroke.up();
      await tester.pump();
    }

    await drawStroke();
    expect(core.setZoomLog10(targetLog10: math.log(8.0) / math.ln10, keepHistory: true), isTrue);
    await drawStroke();
    await tester.pump();
    expect(find.text('8×'), findsWidgets);

    core.undo();
    await tester.pump();
    expect(core.zoomGauge().maxLog10!, lessThan(math.log(4.0) / math.ln10));
  });

  testWidgets('limited zoom range controls lay out cleanly at phone, tablet, and desktop sizes',
      (tester) async {
    addTearDown(tester.view.reset);
    for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1440, 900)]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;

      core.newConfiguredCanvas(
        config: core.NewCanvasConfig(
          spaceKind: core.SpaceKind.infinite,
          pageWidthMm: 210,
          pageHeightMm: 297,
          infiniteZoom: false,
          zoomMinMag: 0.5,
          zoomMaxMag: 4.0,
          defaultPaper: const core.PaperSpecOut(
            pattern: core.PaperPattern.blank,
            paperColor: 0xFFFFFFFF,
            basePattern: core.PaperPattern.grid,
            spacingMm: 8.0,
            marginEnabled: false,
            marginMm: 25.0,
            lineColor: 0xFFCBD5E1,
            imageCoverFit: false,
          ),
          cover: const core.CoverSpecOut(hasCover: false, showTitle: false),
          assets: const [],
        ),
      );

      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.dark(),
        home: CanvasScreen(key: ValueKey(size), title: 'Responsive'),
      ));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('inspector-button')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('canvas-zoom-apply')));
      await tester.pump();
      expect(find.byKey(const ValueKey('canvas-zoom-min')), findsOneWidget);
      expect(find.byKey(const ValueKey('canvas-zoom-max')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'Dark View zoom range at $size');
    }
  });
}
