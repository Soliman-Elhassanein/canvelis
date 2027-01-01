import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/rich/rich_image.dart';
import 'package:canvelis/screens/answer_render.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/rich_fonts.dart';

Future<Uint8List> pixels(RichImage png) async {
  final codec = await ui.instantiateImageCodec(png.bytes);
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      expect((image.width, image.height), (png.width, png.height));
      return Uint8List.sublistView((await image.toByteData(format: ui.ImageByteFormat.rawRgba))!);
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadRichFonts);
  test('a replacement supersedes an in-flight answer', () async {
    final first = renderAnswer(r'$x$');
    final second = renderAnswer(r'$y$');
    expect(await first, isNull);
    expect(await second, isNotNull);
  });

  test('unbreakable math and broken syntax paint every original delimiter', () async {
    final long = 'x' * 200;
    for (final source in [r'$\notacommand$', '\$$long\$', '\$\$$long\$\$', '~~~mermaid\nunknown\n~~~']) {
      final painter = TextPainter(
        text: TextSpan(
          text: source,
          style: const TextStyle(fontSize: 16, color: ui.Color(0xFF000000), fontFamily: 'InstrumentSans', height: 1.4),
        ),
        textDirection: ui.TextDirection.ltr,
      );
      try {
        painter.layout(maxWidth: 616);
        for (final ratio in [0.5, 1.0, 2.0]) {
          final image = (await renderAnswer(source, pixelRatio: ratio))!;
          final width = (640 * ratio).ceil();
          final height = ((24 + painter.height) * ratio).ceil();
          expect((image.width, image.height), (width, height));
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder)..scale(ratio);
          canvas.drawColor(const ui.Color(0xFFFFFFFF), ui.BlendMode.src);
          painter.paint(canvas, const ui.Offset(12, 12));
          final picture = recorder.endRecording();
          try {
            final expected = await picture.toImage(width, height);
            try {
              final data = await expected.toByteData(format: ui.ImageByteFormat.rawRgba);
              expect(await pixels(image), orderedEquals(Uint8List.sublistView(data!)));
            } finally {
              expected.dispose();
            }
          } finally {
            picture.dispose();
          }
        }
      } finally {
        painter.dispose();
      }
    }
  });

  test('work limits apply before layout', () async {
    final ids = List.generate(12, (i) => 'a$i').join(' & ');
    final graph = 'flowchart LR\n$ids --> $ids';
    expect(canRenderAnswer('~~~mermaid\n$graph\n~~~'), isFalse);
    expect(await renderMermaidImage(graph), isNull);
    expect(canRenderAnswer(r'$x$ ' * 33), isFalse);
    expect(canRenderAnswer('~~~mermaid\nflowchart LR\nA --> B\n~~~\n' * 5), isFalse);
    expect(await renderMathImage(r'\rule{999999em}{1em}'), isNull);
    expect(await renderMermaidImage('flowchart LR\nA@{ img: "https://example.invalid/x" }'), isNull);
    expect(await renderMermaidImage('flowchart LR\nA --> B\nclick B "https://example.invalid"'), isNull);
    expect(await renderMermaidImage('flowchart LR\nA[<script>foo()</script>]'), isNull);
    expect(await renderMathImage(r'\includegraphics{file:///local}'), isNull);
  });

  test('standalone rasters include the scale and padding in the budget', () async {
    const graph = 'flowchart TD\n  A[Start] --> B{Choice}\n  B -->|yes| C[Done]\n  B -->|no| A';
    const bounds = RichImageBounds(maxWidth: 512.5, maxHeight: 512.5);
    final image = (await renderMermaidImage(graph, bounds: bounds, pixelRatio: 8))!;
    expect(image.width, lessThanOrEqualTo(512));
    expect(image.height, lessThanOrEqualTo(512));
    await pixels(image);
    expect(await renderMathImage('x', bounds: const RichImageBounds(maxWidth: 16)), isNull);
    for (final bad in [0.0, -1.0, double.nan, double.infinity]) {
      expect(await renderMathImage('x', fontSize: bad), isNull);
      expect(await renderMermaidImage(graph, pixelRatio: bad), isNull);
      expect(await renderAnswer(r'$x$', width: bad), isNull);
      expect(await renderAnswer(r'$x$', bounds: RichImageBounds(maxHeight: bad)), isNull);
    }
  });

  for (final ratio in [0.5, 1.0, 2.0]) {
    test('opaque corners and ink reach the final line at $ratio', () async {
      final answer = 'Start\n' r'$x+1$' '\n${'Wide words ' * 24}\nLast visible line';
      final image = (await renderAnswer(answer, pixelRatio: ratio))!;
      final bytes = await pixels(image);
      for (final x in [0, image.width - 1]) {
        for (final y in [0, image.height - 1]) {
          expect(bytes[4 * (y * image.width + x) + 3], 255);
        }
      }
      var right = 0;
      var bottom = 0;
      for (var i = 0; i < bytes.length; i += 4) {
        if (bytes[i] > 200) continue;
        final x = (i ~/ 4) % image.width;
        final y = i ~/ 4 ~/ image.width;
        if (x > right) right = x;
        if (y > bottom) bottom = y;
      }
      expect(right / ratio, inInclusiveRange(500, 632));
      expect((image.height - bottom) / ratio, inInclusiveRange(8, 30));
    });
  }
}
