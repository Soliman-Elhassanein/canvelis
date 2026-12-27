import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/export/text_export.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pdfium.dart';
import '../support/text_boxes.dart';

const words = '# Title of the page\nSome **bold**, *slanted*, ==highlighted== and ~~struck~~ words with `code` in a line that wraps '
    'over the edge.\n- first office\n1. one\n- [ ] to do\n- [x] done\n> A quoted line\n---\n```\nlet x = 1;\n```\n'
    'مرحبا بالعالم **غامق**\n- قائمة الطلاب 123\nMixed نص عربي inside, 漢字 and 👩‍👩‍👧 too.\nReplacement**WordsThatAreFarTooLongForOneLineOfThisBox**';

Future<Uint8List> export(WidgetTester tester, ExportFormat format) async {
  final job = CanvasExport(snapshot: core.exportSnapshot(viewportW: 1000, viewportH: 800), pages: false,
      overlap: HighlighterOverlap.blend, screenPng: null);
  final bytes = (await tester.runAsync(() => job.bytes(ExportChoice(format, ExportRange.wholeCanvas))))!;
  if (Platform.environment['TEXT_BOX_PICTURES'] case final folder?) File('$folder/export.${format.name}').writeAsBytesSync(bytes);
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    pdfiumPath = testPdfium;
    await RustLib.init();
    await loadTextFonts();
  });
  setUp(() {
    core.newCanvas();
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.zero);
  });

  testWidgets('text background is exported behind the words', (tester) async {
    final id = addText('River');
    expect(core.setTextBackground(id: id, background: 0xFF38BDF8), isTrue);
    final svg = utf8.decode(await export(tester, ExportFormat.svg));
    expect(svg, contains('#38bdf8'));
  });

  Future<String> readBack(WidgetTester tester, Uint8List pdf) async => (await tester.runAsync(() async {
    final folder = await Directory.systemTemp.createTemp('canvelis-text-');
    final path = '${folder.path}/text.pdf';
    await File(path).writeAsBytes(pdf);
    await openPdf(path);
    final text = String.fromCharCodes((await readPdfText(path, 0)).chars);
    await closePdf(path);
    await folder.delete(recursive: true);
    return text;
  }))!;

  testWidgets('recorder exports its name, duration and controls without a sound file', (tester) async {
    final id = core.addRecorder()!;
    expect(core.setRecorderSound(id: id, key: BigInt.one, samples: BigInt.from(65 * 48000)), isTrue);
    final pdf = await export(tester, ExportFormat.pdf);
    final text = await readBack(tester, pdf);
    expect(text, contains('Recording'));
    expect(text, contains('1:05'));
    final svg = utf8.decode(await export(tester, ExportFormat.svg));
    expect(svg, contains('#b3261e'));
    expect(svg, isNot(contains('.opus')));
    expect(await export(tester, ExportFormat.png), isNotEmpty);
    final bytes = await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1)));
    final preview = await tester.runAsync(() => core.previewStrokes(bytes: bytes!, maxPoints: 100));
    expect(preview!.embeds.single.sound, ('Recording 1', BigInt.from(65 * 48000)));
    expect(preview.embedImages, isEmpty);
  });

  testWidgets('text in a PDF is real text that can be found and copied, Arabic too', (tester) async {
    addText(words);
    final pdf = await export(tester, ExportFormat.pdf);
    final text = (await readBack(tester, pdf)).replaceAll('\r\n', '\n');
    for (final line in ['Title of the page', 'Some bold, slanted, highlighted and struck', 'first office', '1. one', 'to do',
      'A quoted line', 'let x = 1;', 'مرحبا بالعالم غامق', 'قائمة الطلاب 123', 'inside, 漢字 and 👩‍👩‍👧 too.']) {
      expect(text, contains(line));
    }
    expect(text.replaceAll('\n', ''), contains('ReplacementWordsThatAreFarTooLongForOneLineOfThisBox'));
    expect(text, isNot(anyOf(contains('**'), contains('=='), contains('[ ]'), contains('```'))));
    expect(pdf.length, lessThan(60000), reason: 'only the used parts of five fonts are inside');
  });

  testWidgets('words sit in every export where they sit on the canvas', (tester) async {
    addText(words);
    final geometry = (await tester.runAsync(() => core.exportGeometry(
        snapshot: core.exportSnapshot(viewportW: 1000, viewportH: 800), range: geo.ExportRange.wholeCanvas, unit: geo.ExportUnit.pt)))!;
    final texts = (await tester.runAsync(() => exportTexts(geometry, outlines: false)))!;
    final box = texts.of(geometry.pages.single.embeds.single)!;
    final layout = TextBoxLayout(words, color: darkTextColor, size: 20, width: geometry.pages.single.embeds.single.pageWidth);
    final lines = {
      for (final block in layout.blocks)
        for (final line in block.painter.computeLineMetrics()) (block.at.dy + line.baseline).toStringAsFixed(3),
    };
    expect({for (final word in box.words) word.baseline.toStringAsFixed(3)}, lines);
    for (final word in box.words.where((word) => word.shaped.glyphs.isNotEmpty)) {
      expect(word.stretch / word.size, closeTo(1, 0.002), reason: '"${word.text}" is shaped as wide as Flutter drew it');
    }
    layout.dispose();
  });

  testWidgets('letters that no bundled font has are drawn as a picture and stay in the text', (tester) async {
    addText('before 漢字 after', color: const Color(0xFFFF0000));
    final pdf = latin1.decode(await export(tester, ExportFormat.pdf));
    expect('/Subtype /Image /Width'.allMatches(pdf), isNotEmpty);
    final svg = utf8.decode(await export(tester, ExportFormat.svg));
    expect('<image '.allMatches(svg), hasLength(1));
    expect(svg, contains('aria-label="before 漢字 after"'));
  });

  testWidgets('an SVG holds outlines, a label for screen readers and no loose marks', (tester) async {
    addText('**a** < "b" & c\nnext');
    final svg = utf8.decode(await export(tester, ExportFormat.svg));
    expect(svg, contains('aria-label="a &lt; &quot;b&quot; &amp; c&#10;next"'));
    expect('<use href="#g'.allMatches(svg).length, 'a<"b"&cnext'.length);
    for (final match in RegExp(r'<use href="#(g\d+-\d+)"').allMatches(svg)) {
      expect(svg, contains('<path id="${match[1]}" d="M'));
    }
  });

  testWidgets('pictures and previews show the text', (tester) async {
    addText('==wide yellow mark==', size: 60, width: 700);
    final yellow = highlightColor.toARGB32() & 0xFFFFFF;
    Future<int> count(Uint8List png) async => (await tester.runAsync(() async {
      final image = (await (await ui.instantiateImageCodec(png)).getNextFrame()).image;
      final pixels = (await image.toByteData())!;
      image.dispose();
      return [for (var i = 0; i < pixels.lengthInBytes; i += 4) if (pixels.getUint32(i) >> 8 == yellow) i].length;
    }))!;
    expect(await count(await export(tester, ExportFormat.png)), greaterThan(10000));
    final folder = Directory.systemTemp.createTempSync('canvelis-text-preview-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final path = '${folder.path}/text.canvelis';
    final preview = (await tester.runAsync(() async {
      await File(path).writeAsBytes(await core.saveDocument(canvasId: List.filled(16, 1)));
      return PreviewCache(cacheDirectory: '${folder.path}/previews').getPreview(path);
    }))!;
    expect(preview.status, PreviewStatus.ready);
    expect(await count(preview.pngBytes!), greaterThan(300));
  });
}
