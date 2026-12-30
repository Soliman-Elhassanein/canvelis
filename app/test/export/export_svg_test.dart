import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/export/svg_writer.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/export.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/export_pages.dart';

ExportStroke _outlineRun(int color, {bool highlighter = false, int? sheet, bool overflow = false}) =>
    ExportStroke(
      color: color,
      highlighter: highlighter,
      sheet: sheet,
      overflow: overflow,
      indexStart: 0,
      indexCount: 0,
      outlineStart: 0,
      outlineCount: 1,
      outlinePointStart: 0,
      bounds: Float32List(4),
    );

Mesh _squareOutline(double x, double y, double size) => Mesh(
  vertices: Float32List(0),
  indices: Uint32List(0),
  outlinePoints: Float32List.fromList([x, y, x + size, y, x + size, y + size, x, y + size]),
  outlineCounts: Uint32List.fromList([4]),
);

ExportPage _page({
  double width = 794,
  double height = 1123,
  double left = 0,
  double top = 0,
  int? desk,
  ExportInfinitePaper? infinite,
  List<ExportSheet> sheets = const [],
  List<ExportEmbed> embeds = const [],
  Mesh? mesh,
  List<ExportStroke> strokes = const [],
}) => exportPage(width: width, height: height, left: left, top: top, desk: desk, infinite: infinite, sheets: sheets, embeds: embeds,
    mesh: mesh, strokes: strokes);

void main() {
  test('page templates export as distinct vector SVG drawings', () {
    final drawings = <String>{};
    for (final pattern in pageTemplates) {
      final svg = utf8.decode(writeSvg(ExportGeometry(
        pages: [_page(sheets: [exportSheet(0, 0, 794, 1123, exportPaper(pattern))])],
        droppedDeepInk: 0, unitPerPx: 1, stackWidth: 794, stackHeight: 1123, images: const [],
      ), overlap: HighlighterOverlap.blend));
      expect(svg, anyOf(contains('<path'), contains('<line')), reason: pattern.name);
      expect(drawings.add(svg), isTrue, reason: pattern.name);
    }
  });

  test('pinned SVG image keeps its data URI and size inside the sheet clip', () {
    final png = File('test/fixtures/embeds/clean/transparent.png').readAsBytesSync();
    final svg = utf8.decode(writeSvg(ExportGeometry(
      pages: [
        _page(width: 100, height: 100, sheets: [exportSheet(10, 10, 90, 90, exportPaper(PaperPattern.blank))],
          embeds: const [ExportEmbed(assetId: 1, left: 5, top: 20, right: 25, bottom: 35, pageWidth: 20,
            sheet: 0, overflow: true, damaged: false, inkFrom: 0)]),
      ],
      droppedDeepInk: 0,
      unitPerPx: 1,
      stackWidth: 100,
      stackHeight: 100,
      images: [ExportImage(assetId: 1, jpeg: false, widthPx: 64, heightPx: 48, bytes: png)],
    ), overlap: HighlighterOverlap.blend));
    expect('data:image/png;base64,${base64Encode(png)}'.allMatches(svg), hasLength(1));
    expect(svg, contains('<use href="#embed-1" transform="matrix(20 0 0 15 5 20)"'));
    expect(svg, contains('<g opacity="0.32">'));
    expect(svg, contains('<rect x="10" y="20" width="15" height="15"/>'));
  });

  test('empty geometry returns a zero-sized valid SVG root', () {
    final svg = utf8.decode(writeSvg(
      const ExportGeometry(pages: [], droppedDeepInk: 0, unitPerPx: 1, stackWidth: 0, stackHeight: 0, images: []),
      overlap: HighlighterOverlap.blend,
    ));
    expect(svg, contains('<svg xmlns="http://www.w3.org/2000/svg" width="0" height="0" viewBox="0 0 0 0"/>'));
  });

  test('renders multi-page stacked SVG with balanced groups, clean outlines, and paper rules', () {
    final svg = utf8.decode(writeSvg(
      ExportGeometry(
        pages: [
          _page(
            width: 794,
            height: 1123,
            left: 0,
            top: 0,
            sheets: [exportSheet(0, 0, 794, 1123, exportPaper(PaperPattern.lined))],
            mesh: _squareOutline(100, 120, 40),
            strokes: [_outlineRun(0xFF202020, sheet: 0)],
          ),
          _page(
            width: 794,
            height: 1123,
            left: 0,
            top: 1147,
            sheets: [exportSheet(0, 0, 794, 1123, exportPaper(PaperPattern.grid))],
            mesh: squareTriangles(200, 220, 30),
            strokes: [triangleRun(0xFF1A56DB, 0, 6, sheet: 0)],
          ),
        ],
        droppedDeepInk: 0,
        unitPerPx: 1,
        stackWidth: 794,
        stackHeight: 2270,
        images: const [],
      ),
      overlap: HighlighterOverlap.blend,
    ));

    expect(svg, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
    expect(svg, contains('width="794" height="2270" viewBox="0 0 794 2270"'));
    expect(svg, contains('<rect x="0" y="0" width="794" height="2270" fill="#ffffff"/>'));
    expect(svg, contains('transform="translate(0, 1147)"'));
    expect(svg, contains('<path fill="#202020" fill-rule="nonzero" d="M 100 120 L 140 120 L 140 160 L 100 160 Z"/>'));
    expect(svg, contains('<path fill="#1a56db" fill-rule="nonzero" d="M 200 220 L 230 220 L 230 250 Z M 200 220 L 230 250 L 200 250 Z"/>'));
    expect(RegExp(r'<line ').allMatches(svg).length, greaterThan(40));
    expect('<g'.allMatches(svg).length, '</g>'.allMatches(svg).length);
    expect(svg.trimRight(), endsWith('</svg>'));
  });

  test('highlighters match light-paper blend modes and dark-paper alpha', () {
    ExportGeometry highlight(int paper, {int color = 0xFFF5C518}) => ExportGeometry(
      pages: [
        _page(
          width: 300,
          height: 300,
          sheets: [exportSheet(0, 0, 300, 300, exportPaper(PaperPattern.blank, color: paper))],
          mesh: _squareOutline(10, 10, 100),
          strokes: [_outlineRun(color, highlighter: true, sheet: 0)],
        ),
      ],
      droppedDeepInk: 0,
      unitPerPx: 1,
      stackWidth: 300,
      stackHeight: 300,
      images: const [],
    );

    final white = utf8.decode(writeSvg(highlight(0xFFFFFFFF, color: 0xFFFFFFFF), overlap: HighlighterOverlap.blend));
    expect(white, contains('fill="#ffffff" fill-opacity="0.376"'));
    expect(white, isNot(contains('mix-blend-mode')));
    final faded = utf8.decode(writeSvg(highlight(0xFFFFFFFF, color: 0x80FFFFFF), overlap: HighlighterOverlap.darken));
    expect(faded, contains('fill="#ffffff" fill-opacity="0.22"'));

    final lightBlend = utf8.decode(writeSvg(highlight(0xFFFFFFFF), overlap: HighlighterOverlap.blend));
    final lightDarken = utf8.decode(writeSvg(highlight(0xFFFFFFFF), overlap: HighlighterOverlap.darken));
    final darkBlend = utf8.decode(writeSvg(highlight(0xFF1E1E1E), overlap: HighlighterOverlap.blend));
    final darkDarken = utf8.decode(writeSvg(highlight(0xFF1E1E1E), overlap: HighlighterOverlap.darken));

    expect(lightBlend, contains('style="mix-blend-mode:darken"'));
    expect(lightDarken, contains('style="mix-blend-mode:multiply"'));
    expect(darkBlend, contains('fill="#f5c518" fill-opacity="0.376"'));
    expect(darkBlend, isNot(contains('mix-blend-mode')));
    final stored = utf8.decode(writeSvg(highlight(0xFF1E1E1E, color: 0x80F5C518), overlap: HighlighterOverlap.blend));
    expect(stored, contains('fill="#f5c518" fill-opacity="0.376"'));
    expect(darkDarken, contains('fill="#f5c518" fill-opacity="0.439"'));
  });

  test('overflow ink sits in a faint layer beneath the sheet and draws page edges and clipped patterns', () {
    final svg = utf8.decode(writeSvg(
      ExportGeometry(
        pages: [
          _page(
            width: 800,
            height: 600,
            desk: 0xFFFFFFFF,
            sheets: [exportSheet(100, 50, 400, 500, exportPaper(PaperPattern.dotted), edge: true)],
            mesh: _squareOutline(380, 100, 60),
            strokes: [_outlineRun(0xFFAA0000, sheet: 0, overflow: true)],
          ),
        ],
        droppedDeepInk: 0,
        unitPerPx: 1,
        stackWidth: 800,
        stackHeight: 600,
        images: const [],
      ),
      overlap: HighlighterOverlap.blend,
    ));

    expect(svg, contains('<rect x="0" y="0" width="800" height="600" fill="#ffffff"/>'));
    expect(svg, contains('<g opacity="0.32">'));
    expect(
      svg.indexOf('<g opacity="0.32">'),
      lessThan(svg.indexOf('<rect x="100" y="50" width="300" height="450" fill="#ffffff"/>')),
    );
    expect(svg, contains('fill="none" stroke="#d5dae2" stroke-width="1"'));
    expect(svg, contains(' h 0.001'));
    expect('<g'.allMatches(svg).length, '</g>'.allMatches(svg).length);
  });

  test('infinite paper dots and embedded background images render into SVG cleanly', () {
    final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xC0, 0, 11, 8, 0, 2, 0, 3, 3, 1, 0x11, 0, 0xFF, 0xD9]);
    final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]);
    final svg = utf8.decode(writeSvg(
      ExportGeometry(
        pages: [
          _page(
            width: 600,
            height: 400,
            infinite: ExportInfinitePaper(
              paper: exportPaper(PaperPattern.dotted),
              pattern: const InfinitePatternFrame(
                coarseSpacingPx: 64, fineSpacingPx: 16, fineAlpha: 0.5, phaseXPx: 3, phaseYPx: 5),
            ),
            sheets: [
              exportSheet(10, 10, 200, 200, exportPaper(PaperPattern.customImage, image: 1)),
              exportSheet(220, 10, 420, 200, exportPaper(PaperPattern.customImage, image: 2)),
            ],
            mesh: _squareOutline(10, 10, 20),
            strokes: [_outlineRun(0xFF202020)],
          ),
        ],
        droppedDeepInk: 0,
        unitPerPx: 1,
        stackWidth: 600,
        stackHeight: 400,
        images: [
          ExportImage(assetId: 1, jpeg: true, widthPx: 3, heightPx: 2, bytes: jpeg),
          ExportImage(assetId: 2, jpeg: false, widthPx: 2, heightPx: 2, bytes: png),
        ],
      ),
      overlap: HighlighterOverlap.blend,
    ));

    expect(svg, contains('href="data:image/jpeg;base64,${base64Encode(jpeg)}"'));
    expect(svg, contains('href="data:image/png;base64,${base64Encode(png)}"'));
    expect(svg, contains('stroke-linecap="round"'));
    expect('<g'.allMatches(svg).length, '</g>'.allMatches(svg).length);
  });

  test('raised embed sits between same-color ink runs on infinite, sheet, and faint overflow passes', () {
    final png = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
    final image = [ExportImage(assetId: 1, jpeg: false, widthPx: 64, heightPx: 48, bytes: png)];

    final infSvg = utf8.decode(writeSvg(ExportGeometry(
      pages: [
        _page(
          width: 200,
          height: 200,
          embeds: const [ExportEmbed(assetId: 1, left: 40, top: 40, right: 120, bottom: 120, pageWidth: 80,
            overflow: false, damaged: false, inkFrom: 1)],
          mesh: Mesh(
            vertices: Float32List(0),
            indices: Uint32List(0),
            outlinePoints: Float32List.fromList([
              10, 50, 90, 50, 90, 70, 10, 70,
              60, 80, 140, 80, 140, 100, 60, 100,
            ]),
            outlineCounts: Uint32List.fromList([4, 4]),
          ),
          strokes: [
            _outlineRun(0xFFFF0000),
            ExportStroke(
              color: 0xFFFF0000,
              highlighter: false,
              sheet: null,
              overflow: false,
              indexStart: 0,
              indexCount: 0,
              outlineStart: 1,
              outlineCount: 1,
              outlinePointStart: 8,
              bounds: Float32List.fromList([60, 80, 140, 100]),
            ),
          ],
        ),
      ],
      droppedDeepInk: 0,
      unitPerPx: 1,
      stackWidth: 200,
      stackHeight: 200,
      images: image,
    ), overlap: HighlighterOverlap.blend));
    final infFirst = infSvg.indexOf('<path fill="#ff0000"');
    final infCard = infSvg.indexOf('<use href="#embed-1"');
    final infSecond = infSvg.indexOf('<path fill="#ff0000"', infFirst + 1);
    expect(infFirst, greaterThan(0));
    expect(infCard, greaterThan(infFirst));
    expect(infSecond, greaterThan(infCard));

    final pageSvg = utf8.decode(writeSvg(ExportGeometry(
      pages: [
        _page(
          width: 200,
          height: 200,
          desk: 0xFFFFFFFF,
          sheets: [exportSheet(20, 20, 100, 180, exportPaper(PaperPattern.blank), edge: true)],
          embeds: const [ExportEmbed(assetId: 1, left: 60, top: 40, right: 140, bottom: 120, pageWidth: 80,
            sheet: 0, overflow: true, damaged: false, inkFrom: 1)],
          mesh: Mesh(
            vertices: Float32List(0),
            indices: Uint32List(0),
            outlinePoints: Float32List.fromList([
              30, 50, 160, 50, 160, 70, 30, 70,
              30, 80, 160, 80, 160, 100, 30, 100,
            ]),
            outlineCounts: Uint32List.fromList([4, 4]),
          ),
          strokes: [
            _outlineRun(0xFFFF0000, sheet: 0, overflow: true),
            ExportStroke(
              color: 0xFFFF0000,
              highlighter: false,
              sheet: 0,
              overflow: true,
              indexStart: 0,
              indexCount: 0,
              outlineStart: 1,
              outlineCount: 1,
              outlinePointStart: 8,
              bounds: Float32List.fromList([30, 80, 160, 100]),
            ),
          ],
        ),
      ],
      droppedDeepInk: 0,
      unitPerPx: 1,
      stackWidth: 200,
      stackHeight: 200,
      images: image,
    ), overlap: HighlighterOverlap.blend));
    final (overflow, overEnd) = _groupBody(pageSvg, '<g opacity="0.32">');
    final overFirst = overflow.indexOf('<path fill="#ff0000"');
    final overCard = overflow.indexOf('<use href="#embed-1"');
    final overSecond = overflow.indexOf('<path fill="#ff0000"', overFirst + 1);
    expect(overFirst, greaterThanOrEqualTo(0));
    expect(overCard, greaterThan(overFirst));
    expect(overSecond, greaterThan(overCard));

    final sheet = pageSvg.substring(overEnd);
    final sheetFirst = sheet.indexOf('<path fill="#ff0000"');
    final sheetCard = sheet.indexOf('<use href="#embed-1"');
    final sheetSecond = sheet.indexOf('<path fill="#ff0000"', sheetFirst + 1);
    expect(sheetFirst, greaterThanOrEqualTo(0));
    expect(sheetCard, greaterThan(sheetFirst));
    expect(sheetSecond, greaterThan(sheetCard));
  });
}

(String, int) _groupBody(String svg, String opening) {
  final start = svg.indexOf(opening);
  final bodyStart = start + opening.length;
  var depth = 1;
  var i = bodyStart;
  while (depth > 0) {
    final open = svg.indexOf('<g', i);
    final close = svg.indexOf('</g>', i);
    if (open != -1 && open < close) {
      depth++;
      i = open + 2;
    } else {
      depth--;
      if (depth == 0) return (svg.substring(bodyStart, close), close + 4);
      i = close + 4;
    }
  }
  throw StateError('Unclosed $opening');
}
