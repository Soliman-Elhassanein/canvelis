import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart' show highlighterInk;
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('in dark mode only inks under 3:1 against the panel preview on paper; light mode never does', () {
    final onPaper = {
      for (final (name, value) in DrawingPresets.pen.colors)
        name: DrawingStylePopover.previewOnPaper(Color(value), BrandTokens.dark.surface),
    };
    expect(onPaper, {
      'Dark ink': true,
      'Blue': false,
      'Red': false,
      'Green': false,
      'Purple': true,
      'Orange': false,
      'White': false,
    });
    for (final (name, value) in DrawingPresets.pen.colors) {
      expect(DrawingStylePopover.previewOnPaper(Color(value), BrandTokens.light.surface), isFalse, reason: name);
    }
  });

  Future<void> open(WidgetTester tester, ThemeData theme, int color) async {
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: Scaffold(body: Center(child: DrawingStylePopover(
        presets: DrawingPresets.pen,
        color: color,
        width: 3,
        onChanged: (_, _) {},
        overlap: HighlighterOverlap.blend,
        onOverlapChanged: (_) {},
      ))),
    ));
    await tester.pumpAndSettle();
  }

  Color? fill(WidgetTester tester, Key key) =>
      (tester.widget<Container>(find.byKey(key)).decoration as BoxDecoration?)?.color;

  testWidgets('dark ink in dark mode shows its size dots and sample stroke on paper', (tester) async {
    await open(tester, CanvelisTheme.dark(), DrawingPresets.darkInk);
    for (var i = 0; i < DrawingPresets.pen.sizes.length; i++) {
      expect(fill(tester, ValueKey('size-dot-$i')), BrandTokens.dark.sheetPlain);
    }
    expect(fill(tester, const ValueKey('sample-stroke')), BrandTokens.dark.sheetPlain);

    await open(tester, CanvelisTheme.dark(), 0xFF1E64E8);
    expect(fill(tester, const ValueKey('size-dot-0')), isNull, reason: 'blue reads on the panel as it is');
    expect(fill(tester, const ValueKey('sample-stroke')), isNull);

    await open(tester, CanvelisTheme.light(), DrawingPresets.darkInk);
    expect(fill(tester, const ValueKey('size-dot-0')), isNull, reason: 'light mode is unchanged');
    expect(fill(tester, const ValueKey('sample-stroke')), isNull);
  });

  Future<ByteData> sample(WidgetTester tester, Color behind, double width, HighlighterOverlap overlap, int paper) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(child: DrawingStylePopover(
      presets: DrawingPresets.highlighter,
      color: DrawingPresets.yellow,
      width: width,
      onChanged: (_, _) {},
      overlap: overlap,
      onOverlapChanged: (_) {},
      paperColor: paper,
    )))));
    final painter = tester.widget<CustomPaint>(find.descendant(
      of: find.byKey(const ValueKey('sample-stroke')), matching: find.byType(CustomPaint))).painter!;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..drawColor(behind, BlendMode.src);
    painter.paint(canvas, const Size(300, 30));
    return (await tester.runAsync(() async => (await recorder.endRecording().toImage(300, 30)).toByteData()))!;
  }

  int rgb(ByteData pixels, int x, int y) => pixels.getUint32((y * 300 + x) * 4) >>> 8;

  for (final paper in [0xFFFFFFFF, PaperPalette.darkCharcoal]) {
    testWidgets('the highlighter sample shows only its paper and strokes, never what lies behind it (${paper.toRadixString(16)})',
        (tester) async {
      for (final overlap in HighlighterOverlap.values) {
        final alone = await sample(tester, const Color(0x00000000), 40, overlap, paper);
        final onPanel = await sample(tester, BrandTokens.dark.surface, 40, overlap, paper);
        expect(onPanel.buffer.asUint8List(), alone.buffer.asUint8List(), reason: overlap.name);
        expect(rgb(alone, 5, 2), paper & 0xFFFFFF, reason: overlap.name);
      }
    });
  }

  testWidgets('the highlighter sample tells the sizes and the overlap choices apart', (tester) async {
    final tint = highlighterInk(DrawingPresets.yellow).toARGB32() & 0xFFFFFF;
    final heights = <int>[];
    for (final width in DrawingPresets.highlighter.sizes) {
      final blend = await sample(tester, Colors.black, width, HighlighterOverlap.blend, 0xFFFFFFFF);
      final darken = await sample(tester, Colors.black, width, HighlighterOverlap.darken, 0xFFFFFFFF);
      expect((rgb(blend, 60, 15), rgb(darken, 60, 15)), (tint, tint), reason: 'one stroke at $width px');
      expect(rgb(blend, 150, 15), tint, reason: 'blended crossing at $width px');
      expect(rgb(darken, 150, 15), lessThan(tint), reason: 'darker crossing at $width px');
      heights.add([for (var y = 0; y < 30; y++) if (rgb(blend, 60, y) == tint) y].length);
    }
    expect(heights.toSet().length, heights.length, reason: '$heights');
    expect(heights.last, lessThan(24), reason: 'the paper shows above and below the widest preset');
  });
}
