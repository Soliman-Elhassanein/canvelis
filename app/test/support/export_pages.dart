import 'dart:typed_data';

import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/export.dart';
import 'package:canvelis/src/rust/stroke.dart';

PaperSpecOut exportPaper(PaperPattern pattern, {int color = 0xFFFFFFFF, int? image}) => PaperSpecOut(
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

ExportSheet exportSheet(double l, double t, double r, double b, PaperSpecOut paper, {bool edge = false}) =>
    ExportSheet(left: l, top: t, right: r, bottom: b, widthMm: 210, heightMm: 297, paper: paper, edge: edge);

ExportStroke triangleRun(int color, int start, int count, {bool highlighter = false, int? sheet, bool overflow = false}) =>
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

Mesh squareTriangles(double x, double y, double size) => Mesh(
  vertices: Float32List.fromList([x, y, x + size, y, x + size, y + size, x, y + size]),
  indices: Uint32List.fromList([0, 1, 2, 0, 3, 2]),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

ExportPage exportPage({
  required double width,
  required double height,
  double left = 0,
  double top = 0,
  int? desk,
  ExportInfinitePaper? infinite,
  List<ExportSheet> sheets = const [],
  List<ExportEmbed> embeds = const [],
  Mesh? mesh,
  List<ExportStroke> strokes = const [],
}) => ExportPage(
  width: width,
  height: height,
  left: left,
  top: top,
  desk: desk,
  infinitePaper: infinite,
  sheets: sheets,
  embeds: embeds,
  mesh: mesh ?? Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0)),
  strokes: strokes,
);
