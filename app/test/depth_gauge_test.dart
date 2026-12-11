import 'dart:typed_data';

import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

core.ZoomGaugeOut _gauge(double current, {double? min, double? max, List<double> flags = const []}) =>
    core.ZoomGaugeOut(currentLog10: current, minLog10: min, maxLog10: max, atMin: false,
      bookmarkLog10: Float64List.fromList(flags));

Future<List<Object>> _pump(WidgetTester tester, {int? pages, int active = 0, core.ZoomGaugeOut? gauge, Size size = const Size(800, 700), String readout = '4.2×'}) async {
  final calls = <Object>[];
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: CanvelisTheme.light(),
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
        zoomLocked: false,
        onJumpBookmark: (i) => calls.add('flag $i'),
        onPage: (p) => calls.add(p),
        onPageMarker: () => calls.add('marker'),
        onAddBookmark: () => calls.add('add'),
        onToggleMinimap: () => calls.add('minimap'),
        onAction: calls.add,
      ),
    )),
  ));
  return calls;
}

void main() {
  test('tick labels use the readout notation', () {
    expect(DepthGauge.tickLabel(-1), '1/10×');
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
      expect(find.text('1/10×'), findsOneWidget);
      expect(find.text('-4817'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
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
}
