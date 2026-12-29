import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart' show InkPoints, VelloInk;
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

void main() {
  test('bulk append grows past double capacity and preserves fractional coordinates', () {
    final source = Float32List.fromList([for (var i = 0; i < 3004; i++) i / 7]);
    final points = InkPoints()
      ..add(3, 4)
      ..addAxis(source, 2, 3002, -1.3, 0.7, 10240.1, -0.2, 1.5);
    expect(points.length, 3002);
    expect([points[0], points[1]], [3, 4]);
    for (var i = 2; i < 3002; i += 2) {
      expect(points[i], (-1.3 * source[i] + 10240.1) * 1.5);
      expect(points[i + 1], (0.7 * source[i + 1] - 0.2) * 1.5);
    }
  });

  test('reflected interior and clipped contours retain one wide flush budget', () {
    final shape = VelloInk.of(rectMesh(0, 0, 20, 10), [outlineRun(0xffff0000)])!;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final ink = ScreenInk(const ui.Size(1200, 100), 1.5, maxPixels: 0);
    for (final x in [1100.0, 10.0]) {
      ink.add(canvas, shape, (a: -1.0, b: 0.0, c: 0.0, d: -2.0, x: x, y: 30.0));
    }
    expect(ink.usage.pixels, 0);
    expect(() => ink.flush(canvas), throwsA(isA<ScreenInkBudgetExceeded>()));
    expect(ink.usage.pixels, 1651 * 32);
    recorder.endRecording().dispose();
  });
}
