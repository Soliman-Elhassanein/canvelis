import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/export/pdf_writer.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/export.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

const _a4 = (595.276, 841.89);

PaperSpecOut _paper(PaperPattern pattern, {int color = 0xFFFFFFFF, int? image}) => PaperSpecOut(
  pattern: pattern,
  paperColor: color,
  basePattern: PaperPattern.lined,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 25,
  lineColor: 0xFFD6DCE6,
  imageAssetId: image,
  imageCoverFit: true,
);

ExportSheet _sheet(double l, double t, double r, double b, PaperSpecOut paper, {bool edge = false}) =>
    ExportSheet(left: l, top: t, right: r, bottom: b, widthMm: 210, heightMm: 297, paper: paper, edge: edge);

ExportStroke _run(int color, int start, int count, {bool highlighter = false, int? sheet, bool overflow = false}) =>
    ExportStroke(
      color: color,
      highlighter: highlighter,
      sheet: sheet,
      overflow: overflow,
      indexStart: start,
      indexCount: count,
      outlineStart: 0,
      outlineCount: 0,
      outlinePointStart: 0,
      bounds: Float32List(4),
    );

Mesh _square(double x, double y, double size) => Mesh(
  vertices: Float32List.fromList([x, y, x + size, y, x + size, y + size, x, y + size]),
  indices: Uint32List.fromList([0, 1, 2, 0, 3, 2]),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

ExportPage _page({
  double width = 595.276,
  double height = 841.89,
  int? desk,
  ExportInfinitePaper? infinite,
  List<ExportSheet> sheets = const [],
  List<ExportEmbed> embeds = const [],
  Mesh? mesh,
  List<ExportStroke> strokes = const [],
}) => ExportPage(
  width: width,
  height: height,
  left: 0,
  top: 0,
  desk: desk,
  infinitePaper: infinite,
  sheets: sheets,
  embeds: embeds,
  mesh: mesh ?? Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0)),
  strokes: strokes,
);

ExportGeometry _geometry(List<ExportPage> pages) => ExportGeometry(
  pages: pages,
  droppedDeepInk: 0,
  unitPerPx: 0.75,
  stackWidth: pages.first.width,
  stackHeight: pages.first.height,
  images: const [],
);

class _Pdf {
  _Pdf(this.bytes) {
    text = latin1.decode(bytes);
    final start = int.parse(RegExp(r'startxref\n(\d+)\n%%EOF\n$').firstMatch(text)!.group(1)!);
    final table = RegExp(r'^xref\n0 (\d+)\n').firstMatch(text.substring(start))!;
    final count = int.parse(table.group(1)!);
    final rows = text.substring(start + table.end).split('\n');
    for (var id = 1; id < count; id++) {
      final offset = int.parse(rows[id].substring(0, 10));
      final head = '$id 0 obj\n';
      expect(text.substring(offset, offset + head.length), head, reason: 'xref entry $id points at its object');
      final end = text.indexOf('\nendobj\n', offset);
      final body = text.substring(offset + head.length, end);
      objects[id] = body;
      final stream = body.indexOf('\nstream\n');
      if (stream >= 0) {
        final data = bytes.sublist(offset + head.length + stream + 8, offset + head.length + body.lastIndexOf('\nendstream'));
        final length = int.parse(RegExp(r'/Length (\d+)').firstMatch(body)!.group(1)!);
        expect(data.length, length, reason: 'object $id stream length');
        streams[id] = body.contains('/FlateDecode') ? Uint8List.fromList(ZLibCodec().decode(data)) : data;
      }
    }
  }

  final Uint8List bytes;
  late final String text;
  final objects = <int, String>{};
  final streams = <int, Uint8List>{};

  List<String> get pages => [for (final o in objects.values) if (RegExp(r'/Type /Page\b(?!s)').hasMatch(o)) o];

  List<double> mediaBox(String page) => RegExp(r'/MediaBox \[([^\]]+)\]')
      .firstMatch(page)!
      .group(1)!
      .split(' ')
      .map(double.parse)
      .toList();

  String content(String page) {
    final id = int.parse(RegExp(r'/Contents (\d+) 0 R').firstMatch(page)!.group(1)!);
    return latin1.decode(streams[id]!);
  }

  String? form(String page) {
    final match = RegExp(r'/Fx\d+ (\d+) 0 R').firstMatch(page);
    return match == null ? null : objects[int.parse(match.group(1)!)];
  }

  String? formContent(String page) {
    final match = RegExp(r'/Fx\d+ (\d+) 0 R').firstMatch(page);
    return match == null ? null : latin1.decode(streams[int.parse(match.group(1)!)]!);
  }
}

List<List<double>> _triangles(String content) => [
  for (final m in RegExp(r'(\S+) (\S+) m\n(\S+) (\S+) l\n(\S+) (\S+) l\nh\n').allMatches(content))
    [for (var i = 1; i <= 6; i++) double.parse(m.group(i)!)],
];

double _cross(List<double> t) => (t[2] - t[0]) * (t[5] - t[1]) - (t[3] - t[1]) * (t[4] - t[0]);

void main() {
  test('a page canvas becomes one valid PDF page per page at the paper size', () {
    final pdf = _Pdf(writePdf(
      _geometry([
        _page(sheets: [_sheet(0, 0, _a4.$1, _a4.$2, _paper(PaperPattern.lined))],
          mesh: _square(100, 100, 50), strokes: [_run(0xFF202020, 0, 6, sheet: 0)]),
        _page(sheets: [_sheet(0, 0, _a4.$1, _a4.$2, _paper(PaperPattern.grid))]),
      ]),
      overlap: HighlighterOverlap.blend,
    ));
    expect(pdf.text, startsWith('%PDF-1.4\n'));
    expect(pdf.text, endsWith('%%EOF\n'));
    expect(pdf.text, contains('/Type /Catalog'));
    expect(RegExp(r'/Count 2').hasMatch(pdf.text), isTrue);
    expect(pdf.pages, hasLength(2));
    for (final page in pdf.pages) {
      expect(pdf.mediaBox(page), [0, 0, 595.276, 841.89]);
    }
    final first = pdf.content(pdf.pages[0]);
    expect(first, startsWith('1 0 0 -1 0 841.89 cm\n'), reason: 'y runs down, as on screen');
    expect(first, contains('1 1 1 rg\n'), reason: 'the white paper fills the page');
    expect(RegExp(r' l\nS\n').allMatches(first).length, greaterThan(20), reason: 'lined paper rules are vector lines');
    expect(RegExp(r' l\nS\n').allMatches(pdf.content(pdf.pages[1])).length, greaterThan(40), reason: 'grid lines');
    final triangles = _triangles(first);
    expect(triangles, hasLength(2), reason: 'one stroke run is one path of its triangles');
    expect(triangles.every((t) => _cross(t) > 0), isTrue, reason: 'every triangle turns the same way');
    expect(RegExp(r'h\nf\nQ\n').allMatches(first).length, 1, reason: 'filled once with the nonzero rule');
    expect(first, contains('0.125 0.125 0.125 rg'));
  });

  test('highlighters blend as the screen does for each overlap setting and on dark paper', () {
    ExportGeometry highlight(int paper) => _geometry([
      _page(
        sheets: [_sheet(0, 0, 300, 300, _paper(PaperPattern.blank, color: paper))],
        mesh: _square(10, 10, 100),
        strokes: [_run(0xFFF5C518, 0, 6, highlighter: true, sheet: 0)],
      ),
    ]);
    String page(ExportGeometry g, HighlighterOverlap overlap) {
      final pdf = _Pdf(writePdf(g, overlap: overlap));
      return '${pdf.pages.single}\n${pdf.objects.values.join('\n')}\n${pdf.content(pdf.pages.single)}';
    }

    expect(page(highlight(0xFFFFFFFF), HighlighterOverlap.blend), contains('/BM /Darken'));
    expect(page(highlight(0xFFFFFFFF), HighlighterOverlap.darken), contains('/BM /Multiply'));
    final dark = page(highlight(0xFF1E1E1E), HighlighterOverlap.blend);
    expect(dark, contains('/ca 0.376'), reason: '96 of 255, the dark-paper highlighter layer');
    expect(dark, isNot(contains('/BM /Darken')));
    expect(page(highlight(0xFF1E1E1E), HighlighterOverlap.darken), contains('/ca 0.439'));
  });

  test('ink off a page is faint in its own group under the sheet, and the sheet has its edge', () {
    final pdf = _Pdf(writePdf(
      _geometry([
        _page(
          width: 750,
          height: 600,
          desk: 0xFFFFFFFF,
          sheets: [_sheet(100, 50, 400, 500, _paper(PaperPattern.blank), edge: true)],
          mesh: _square(380, 100, 60),
          strokes: [_run(0xFFAA0000, 0, 6, sheet: 0, overflow: true)],
        ),
      ]),
      overlap: HighlighterOverlap.blend,
    ));
    final page = pdf.pages.single;
    final content = pdf.content(page);
    expect(pdf.form(page), contains('/Group << /S /Transparency >>'));
    expect(_triangles(pdf.formContent(page)!), hasLength(2));
    expect(pdf.objects.values.any((o) => o.contains('/ca 0.32 /CA 0.32')), isTrue);
    expect(content.indexOf('/Fx0 Do'), lessThan(content.indexOf('100 50 300 450 re\nW n')),
        reason: 'the faint layer goes under the sheet');
    expect(_triangles(content), hasLength(2), reason: 'and the ink is drawn again inside the sheet');
    expect(content, contains('0.835 0.855 0.886 RG\n0.75 w\n100 50 300 450 re\nS\n'), reason: 'a 1 px page edge');
    expect(content, startsWith('1 0 0 -1 0 600 cm\n1 1 1 rg\n0 0 750 600 re f\n'), reason: 'a plain white desk');
  });

  test('a far-off page reaches the file cut to the page, with no huge numbers', () {
    final pdf = _Pdf(writePdf(
      _geometry([
        _page(width: 300, height: 200, desk: 0xFFFFFFFF,
          sheets: [_sheet(-1e9, -1e9, 1e9, 1e9, _paper(PaperPattern.dotted), edge: true)]),
      ]),
      overlap: HighlighterOverlap.blend,
    ));
    final numbers = RegExp(r'-?\d+(\.\d+)?').allMatches(pdf.content(pdf.pages.single)).map((m) => double.parse(m.group(0)!));
    expect(numbers.every((n) => n.abs() <= 1000), isTrue);
  });

  test('an infinite canvas draws its paper pattern across the page', () {
    final pdf = _Pdf(writePdf(
      _geometry([
        _page(
          width: 750,
          height: 600,
          infinite: ExportInfinitePaper(
            paper: _paper(PaperPattern.dotted),
            pattern: const InfinitePatternFrame(
              coarseSpacingPx: 64, fineSpacingPx: 16, fineAlpha: 0.5, phaseXPx: 3, phaseYPx: 5),
          ),
          mesh: _square(10, 10, 5),
          strokes: [_run(0xFF202020, 0, 6)],
        ),
      ]),
      overlap: HighlighterOverlap.blend,
    ));
    final content = pdf.content(pdf.pages.single);
    expect(content, contains('1 J\n'), reason: 'dots are round-capped points');
    expect(RegExp(r'(\S+) (\S+) m\n\1 \2 l\n').allMatches(content).length, greaterThan(500));
    expect(_triangles(content), hasLength(2));
  });

  test('pinned PDF images are clipped to the sheet and painted before ink', () {
    final page = _page(
      width: 100,
      height: 100,
      sheets: [_sheet(10, 10, 90, 90, _paper(PaperPattern.blank))],
      embeds: const [
        ExportEmbed(assetId: 1, left: 5, top: 20, right: 25, bottom: 35, pageWidth: 20, sheet: 0,
          overflow: true, damaged: false, inkFrom: 0),
        ExportEmbed(assetId: 2, left: 10, top: 20, right: 30, bottom: 35, pageWidth: 20, sheet: 0,
          overflow: false, damaged: false, inkFrom: 0),
      ],
      mesh: _square(13, 21, 10),
      strokes: [_run(0xFF000000, 0, 6, sheet: 0)],
    );
    final jpeg = File('test/fixtures/embeds/clean/baseline.jpg').readAsBytesSync();
    final pdf = _Pdf(writePdf(_geometry([page]), overlap: HighlighterOverlap.blend, images: {
      1: PdfImage.jpeg(jpeg, 64, 48, components: 3),
      2: PdfImage.rgba(Uint8List.fromList([23, 65, 108, 128]), 1, 1),
    }));
    final stream = pdf.content(pdf.pages.single);
    expect(stream, contains('10 20 15 15 re\nW n\n20 0 0 -15 5 35 cm /Im1 Do Q'));
    expect(stream.indexOf('/Im1 Do'), lessThan(stream.indexOf('/Im2 Do')));
    expect(stream.indexOf('/Im2 Do'), lessThan(stream.indexOf('13 21 m')));
    final jpegId = pdf.objects.entries.singleWhere((e) => e.value.contains('/DCTDecode')).key;
    expect(pdf.streams[jpegId], jpeg);
    final rgb = pdf.objects.values.singleWhere((o) => o.contains('/SMask'));
    final maskId = int.parse(RegExp(r'/SMask (\d+) 0 R').firstMatch(rgb)!.group(1)!);
    expect(pdf.streams[maskId], [128]);
  });

  test('background images go in as JPEG or as RGB with an alpha mask', () {
    final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xC0, 0, 11, 8, 0, 2, 0, 3, 3, 1, 0x11, 0, 0xFF, 0xD9]);
    expect(jpegComponents(jpeg), 3);
    expect(jpegFitsPdf(jpeg), isTrue);
    final rgba = Uint8List.fromList([255, 0, 0, 255, 0, 255, 0, 128]);
    final pdf = _Pdf(writePdf(
      _geometry([
        _page(sheets: [_sheet(0, 0, _a4.$1, _a4.$2, _paper(PaperPattern.customImage, image: 1))]),
        _page(sheets: [_sheet(0, 0, _a4.$1, _a4.$2, _paper(PaperPattern.customImage, image: 2))]),
      ]),
      overlap: HighlighterOverlap.blend,
      images: {1: PdfImage.jpeg(jpeg, 3, 2, components: 3), 2: PdfImage.rgba(rgba, 2, 1)},
    ));
    final images = pdf.objects.entries.where((e) => e.value.contains('/Subtype /Image')).toList();
    expect(images.where((e) => e.value.contains('/DCTDecode')).single.key, isNot(isNull));
    expect(pdf.streams[images.firstWhere((e) => e.value.contains('/DCTDecode')).key], jpeg,
        reason: 'the JPEG is passed through untouched');
    final rgb = images.firstWhere((e) => e.value.contains('/SMask'));
    expect(pdf.streams[rgb.key], [255, 0, 0, 0, 255, 0]);
    final mask = int.parse(RegExp(r'/SMask (\d+) 0 R').firstMatch(rgb.value)!.group(1)!);
    expect(pdf.streams[mask], [255, 128]);
    for (final page in pdf.pages) {
      expect(pdf.content(page), matches(RegExp(r' cm /Im\d Do Q')));
    }
  });

  test('raised embed sits between ink runs on infinite, sheet, and faint overflow streams', () {
    final images = {1: PdfImage.rgba(Uint8List.fromList([0, 0, 255, 255]), 1, 1)};
    final mesh = Mesh(
      vertices: Float32List.fromList([
        10, 10, 50, 10, 50, 20, 10, 20,
        10, 40, 50, 40, 50, 50, 10, 50,
      ]),
      indices: Uint32List.fromList([0, 1, 2, 0, 3, 2, 4, 5, 6, 4, 7, 6]),
      outlinePoints: Float32List(0),
      outlineCounts: Uint32List(0),
    );

    final inf = _Pdf(writePdf(_geometry([
      _page(
        width: 200,
        height: 200,
        embeds: const [ExportEmbed(assetId: 1, left: 20, top: 10, right: 80, bottom: 70, pageWidth: 60,
          overflow: false, damaged: false, inkFrom: 1)],
        mesh: mesh,
        strokes: [_run(0xFFFF0000, 0, 6), _run(0xFFFF0000, 6, 6)],
      ),
    ]), overlap: HighlighterOverlap.blend, images: images));
    final infStream = inf.content(inf.pages.single);
    final infFirst = infStream.indexOf('10 10 m');
    final infCard = infStream.indexOf('/Im1 Do');
    final infSecond = infStream.indexOf('10 40 m');
    expect(infFirst, greaterThan(0));
    expect(infCard, greaterThan(infFirst));
    expect(infSecond, greaterThan(infCard));

    final paged = _Pdf(writePdf(_geometry([
      _page(
        width: 200,
        height: 200,
        desk: 0xFFFFFFFF,
        sheets: [_sheet(20, 20, 100, 180, _paper(PaperPattern.blank), edge: true)],
        embeds: const [ExportEmbed(assetId: 1, left: 60, top: 10, right: 140, bottom: 70, pageWidth: 80,
          sheet: 0, overflow: true, damaged: false, inkFrom: 1)],
        mesh: mesh,
        strokes: [_run(0xFFFF0000, 0, 6, sheet: 0, overflow: true), _run(0xFFFF0000, 6, 6, sheet: 0, overflow: true)],
      ),
    ]), overlap: HighlighterOverlap.blend, images: images));
    final form = paged.formContent(paged.pages.single)!;
    expect(form.indexOf('10 10 m'), greaterThanOrEqualTo(0));
    expect(form.indexOf('/Im1 Do'), greaterThan(form.indexOf('10 10 m')));
    expect(form.indexOf('10 40 m'), greaterThan(form.indexOf('/Im1 Do')));
    final content = paged.content(paged.pages.single);
    expect(content.indexOf('10 10 m'), greaterThan(0));
    expect(content.indexOf('/Im1 Do'), greaterThan(content.indexOf('10 10 m')));
    expect(content.indexOf('10 40 m'), greaterThan(content.indexOf('/Im1 Do')));
  });
}
