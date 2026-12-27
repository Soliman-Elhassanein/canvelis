import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/theme/endless_sheet.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> _render(EndlessSheetPainter painter, int px) async {
  final recorder = ui.PictureRecorder();
  painter.paint(Canvas(recorder), Size.square(px.toDouble()));
  final picture = recorder.endRecording();
  final image = await picture.toImage(px, px);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  testWidgets('the application mark carries all four theme colours', (tester) async {
    await tester.runAsync(() async {
      for (final brightness in Brightness.values) {
        final colors = BrandTokens.resolve(AppPalette.presets.firstWhere((p) => p.name == 'Arctic'), brightness);
        final rgba = await _render(EndlessSheetPainter(colors: colors), 128);
        final pixels = <int>{
          for (var i = 0; i < rgba.length; i += 4)
            rgba[i + 3] << 24 | rgba[i] << 16 | rgba[i + 1] << 8 | rgba[i + 2],
        };
        for (final color in [colors.ink, colors.surface, colors.desk, colors.penTip]) {
          expect(pixels, contains(color.toARGB32()));
        }
      }
    });
  });

  testWidgets('the end of the zoom loop matches its start (no visible jump)', (tester) async {
    await tester.runAsync(() async {
      const px = 256;
      final start = await _render(const EndlessSheetPainter(loop: 0), px);
      final end = await _render(const EndlessSheetPainter(loop: 1), px);
      final middle = await _render(const EndlessSheetPainter(loop: 0.5), px);
      var differing = 0, middleDiffering = 0;
      for (var i = 0; i < start.length; i += 4) {
        var worst = 0, worstMiddle = 0;
        for (var c = 0; c < 3; c++) {
          worst = (start[i + c] - end[i + c]).abs() > worst ? (start[i + c] - end[i + c]).abs() : worst;
          final m = (start[i + c] - middle[i + c]).abs();
          worstMiddle = m > worstMiddle ? m : worstMiddle;
        }
        if (worst > 24) differing++;
        if (worstMiddle > 24) middleDiffering++;
      }
      final pixels = start.length ~/ 4;
      expect(differing / pixels, lessThan(0.002), reason: '$differing of $pixels pixels differ');
      expect(middleDiffering / pixels, greaterThan(0.05), reason: 'mid-loop frames must actually move');
    });
  });

  test('the small version has exactly 3 sheets and a larger dot', () {
    expect(EndlessSheetPainter.sheets(small: true), hasLength(3));
    expect(EndlessSheetPainter.dotRadius(small: true), greaterThan(EndlessSheetPainter.dotRadius()));
    expect(EndlessSheetPainter.sheets(), hasLength(12));
  });

  test('SVG output carries the same sheets as the painter', () {
    final svg = EndlessSheetPainter.toSvg();
    expect(RegExp('<rect x=').allMatches(svg), hasLength(EndlessSheetPainter.sheets().length));
    expect(svg, contains('fill="#E4532F"'));
    expect(RegExp('<rect x=').allMatches(EndlessSheetPainter.toSvg(small: true)), hasLength(3));
    expect(EndlessSheetPainter.toSvg(animate: true), contains('animateTransform'));
  });
}
