import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart' show Alignment, BoxFit, applyBoxFit;

import '../canvas/render/flutter_presenter.dart' show highlighterInk;
import '../canvas/render/paper_painter.dart';
import '../settings.dart' show HighlighterOverlap;
import '../src/rust/api.dart' show PaperPattern, PaperSpecOut;
import '../src/rust/export.dart';
import 'text_export.dart';

Uint8List writeSvg(
  ExportGeometry geometry, {
  required HighlighterOverlap overlap,
  ExportTexts texts = const ExportTexts(),
}) {
  if (geometry.pages.isEmpty) {
    return Uint8List.fromList(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg" width="0" height="0" viewBox="0 0 0 0"/>\n'));
  }
  final totalWidth = geometry.stackWidth > 0 ? geometry.stackWidth : geometry.pages.first.width;
  final totalHeight = geometry.stackHeight > 0 ? geometry.stackHeight : geometry.pages.first.height;
  final images = {for (final image in [...geometry.images, ...texts.pictures]) image.assetId: image};
  final writer = _SvgWriter(geometry.unitPerPx, overlap, images, texts);

  if (geometry.pages.length > 1) {
    writer.body.writeln('<rect x="0" y="0" width="${_n(totalWidth)}" height="${_n(totalHeight)}" fill="#ffffff"/>');
  }
  for (final page in geometry.pages) {
    writer.writePage(page);
  }

  final out = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln(
      '<svg xmlns="http://www.w3.org/2000/svg" width="${_n(totalWidth)}" height="${_n(totalHeight)}" '
      'viewBox="0 0 ${_n(totalWidth)} ${_n(totalHeight)}">',
    );
  if (writer.defs.isNotEmpty) {
    out
      ..writeln('<defs>')
      ..write(writer.defs)
      ..writeln('</defs>');
  }
  out
    ..write(writer.body)
    ..writeln('</svg>');
  return Uint8List.fromList(utf8.encode(out.toString()));
}

const _outlineEm = 1000;

class _SvgWriter {
  _SvgWriter(this.unitPerPx, this.overlap, this.images, this.texts) {
    for (final FontPart(:font, :outlines) in texts.fonts) {
      for (final (glyph, path) in outlines) {
        if (path.isNotEmpty) defs.writeln('<path id="g$font-$glyph" d="$path"/>');
      }
    }
  }

  final double unitPerPx;
  final HighlighterOverlap overlap;
  final Map<int, ExportImage> images;
  final ExportTexts texts;
  final defs = StringBuffer();
  final _embedImages = <int>{};
  final body = StringBuffer();
  int _nextClip = 0;

  String addClip(ui.Rect rect) {
    final id = 'c${_nextClip++}';
    final w = math.max(0.0, rect.width);
    final h = math.max(0.0, rect.height);
    defs.writeln('<clipPath id="$id"><rect x="${_n(rect.left)}" y="${_n(rect.top)}" width="${_n(w)}" height="${_n(h)}"/></clipPath>');
    return id;
  }

  void writePage(ExportPage page) {
    final pageRect = ui.Rect.fromLTWH(0, 0, page.width, page.height);
    final clipId = addClip(pageRect);
    final hasOffset = page.left != 0 || page.top != 0;
    final transform = hasOffset ? ' transform="translate(${_n(page.left)}, ${_n(page.top)})"' : '';
    body.writeln('<g$transform clip-path="url(#$clipId)" style="isolation:isolate">');

    if (page.desk case final color?) {
      body.writeln('<rect x="0" y="0" width="${_n(page.width)}" height="${_n(page.height)}"${_fillAttrs(color)}/>');
    }
    if (page.infinitePaper case final paper?) {
      final canvas = _SvgCanvas(body, addClip, pageRect)
        ..save()
        ..scale(unitPerPx);
      paintInfinitePaper(
        canvas,
        ui.Size(page.width / unitPerPx, page.height / unitPerPx),
        paper.paper,
        paper.pattern,
      );
      canvas
        ..restore()
        ..finish();
    }
    _writeOverflow(page);
    for (var i = 0; i < page.sheets.length; i++) {
      _writeSheet(page, i, pageRect);
    }
    _writeLayer(page, null, pageRect);
    body.writeln('</g>');
  }

  bool _darkPaper(ExportPage page, int? sheet) {
    final paper = sheet == null ? page.infinitePaper?.paper : page.sheets[sheet].paper;
    return paper != null && isDarkPaper(paper.paperColor);
  }

  void _writeOverflow(ExportPage page) {
    final visible = ui.Rect.fromLTWH(0, 0, page.width, page.height);
    for (var i = 0; i < page.sheets.length; i++) {
      if (!page.strokes.any((run) => run.overflow && run.sheet == i) &&
          !page.embeds.any((embed) => embed.overflow && embed.sheet == i)) {
        continue;
      }
      body.writeln('<g opacity="0.32">');
      _writeLayer(page, i, visible, overflow: true);
      body.writeln('</g>');
    }
  }

  void _writeSheet(ExportPage page, int index, ui.Rect pageRect) {
    final sheet = page.sheets[index];
    final rect = ui.Rect.fromLTRB(sheet.left, sheet.top, sheet.right, sheet.bottom);
    final visible = rect.intersect(pageRect);
    if (visible.isEmpty) return;
    final dark = isDarkPaper(sheet.paper.paperColor);
    final clipId = addClip(visible);
    body.writeln('<g clip-path="url(#$clipId)" style="isolation:isolate">');

    final pxRect = ui.Rect.fromLTRB(
      rect.left / unitPerPx,
      rect.top / unitPerPx,
      rect.right / unitPerPx,
      rect.bottom / unitPerPx,
    );
    final canvas = _SvgCanvas(body, addClip, visible)
      ..save()
      ..scale(unitPerPx);
    paintPagePaper(
      canvas,
      pxRect,
      sheet.paper,
      pageWidthMm: sheet.widthMm,
      pageHeightMm: sheet.heightMm,
      cullRect: ui.Rect.fromLTWH(0, 0, page.width / unitPerPx, page.height / unitPerPx),
    );
    canvas
      ..restore()
      ..finish();

    _writeImage(sheet.paper, rect, visible);
    _writeLayer(page, index, visible);
    body.writeln('</g>');

    if (sheet.edge) {
      final edgeRect = rect.intersect(pageRect.inflate(unitPerPx));
      if (!edgeRect.isEmpty) {
        final edgeColor = pageEdgeColor(darkPaper: dark).toARGB32();
        body.writeln(
          '<rect x="${_n(edgeRect.left)}" y="${_n(edgeRect.top)}" '
          'width="${_n(edgeRect.width)}" height="${_n(edgeRect.height)}" '
          'fill="none" stroke="${_hex(edgeColor)}" stroke-width="${_n(unitPerPx)}"/>',
        );
      }
    }
  }

  void _writeImage(PaperSpecOut paper, ui.Rect rect, ui.Rect visible) {
    final id = paper.imageAssetId;
    if (paper.pattern != PaperPattern.customImage || id == null) return;
    final image = images[id];
    if (image == null || image.bytes.isEmpty) return;
    final size = ui.Size(image.widthPx.toDouble(), image.heightPx.toDouble());
    final fitted = applyBoxFit(paper.imageCoverFit ? BoxFit.cover : BoxFit.contain, size, rect.size);
    final source = Alignment.center.inscribe(fitted.source, ui.Offset.zero & size);
    final target = Alignment.center.inscribe(fitted.destination, rect);
    if (source.isEmpty || target.isEmpty) return;
    final clipped = target.intersect(visible);
    if (clipped.isEmpty) return;
    final k = target.width / source.width;
    final whole = ui.Rect.fromLTWH(
      target.left - source.left * k,
      target.top - source.top * k,
      size.width * k,
      size.height * k,
    );
    _drawImage(image, whole, clipped);
  }

  void _writeLayer(ExportPage page, int? sheet, ui.Rect visible, {bool overflow = false}) {
    var next = 0;
    void strokesUntil(int stop) {
      while (next < stop && next < page.strokes.length) {
        final run = page.strokes[next++];
        if (run.sheet == sheet && (!overflow || run.overflow)) {
          _writeStroke(page, run, darkPaper: _darkPaper(page, run.sheet));
        }
      }
    }

    for (final embed in page.embeds) {
      if (embed.sheet != sheet || (overflow && !embed.overflow)) continue;
      strokesUntil(embed.inkFrom);
      _writeEmbed(embed, visible);
    }
    strokesUntil(page.strokes.length);
  }

  void _writeEmbed(ExportEmbed embed, ui.Rect visible) {
    final rect = ui.Rect.fromLTRB(embed.left, embed.top, embed.right, embed.bottom);
    final clip = rect.intersect(visible);
    if (clip.isEmpty) return;
    if (embed.text != null) {
      if (texts.of(embed) case final box?) _writeText(box, rect.topLeft, rect.width / embed.pageWidth);
      return;
    }
    final image = images[embed.assetId];
    if (embed.damaged || image == null || image.bytes.isEmpty) {
      body.writeln('<rect x="${_n(clip.left)}" y="${_n(clip.top)}" '
          'width="${_n(clip.width)}" height="${_n(clip.height)}" fill="#bdbdbd"/>');
    } else {
      final id = 'embed-${image.assetId}';
      if (_embedImages.add(image.assetId)) {
        defs.writeln('<image id="$id" width="1" height="1" preserveAspectRatio="none" '
            'href="data:${_imageMime(image)};base64,${base64Encode(image.bytes)}"/>');
      }
      final clipId = addClip(clip);
      body.writeln('<g clip-path="url(#$clipId)"><use href="#$id" '
          'transform="matrix(${_n(rect.width)} 0 0 ${_n(rect.height)} ${_n(rect.left)} ${_n(rect.top)})"/></g>');
    }
  }

  void _writeText(TextBoxOut box, ui.Offset at, double scale) {
    ui.Offset place(ui.Offset point) => at + point * scale;
    body.writeln('<g role="img" aria-label="${const HtmlEscape().convert(box.plain).replaceAll('\n', '&#10;')}">');
    for (final shape in box.shapes) {
      final color = shape.color.toARGB32();
      final steps = [
        for (final (step, to) in pathOf(shape)) [step, for (final point in to.map(place)) '${fine(point.dx)} ${fine(point.dy)}'].join(' '),
      ].join(' ');
      body.writeln('<path${shape.stroke > 0 ? '${_strokeAttrs(color, shape.stroke * scale, cap: ui.StrokeCap.round)} '
          'stroke-linejoin="round"' : _fillAttrs(color)} d="$steps"/>');
    }
    for (final word in box.words) {
      if (word.picture case (:final id, place: final area)) {
        final whole = place(area.topLeft) & area.size * scale;
        _drawImage(images[id]!, whole, whole);
        continue;
      }
      if (word.shaped.glyphs.isEmpty || word.text == ' ') continue;
      final size = word.size * scale / _outlineEm;
      body.write('<g${_fillAttrs(word.color.toARGB32())}>');
      for (final glyph in word.shaped.glyphs) {
        final to = place(ui.Offset(word.place.left + glyph.x * word.stretch, word.baseline - glyph.y * word.size));
        body.write('<use href="#g${glyph.font}-${glyph.glyph}" transform="matrix(${fine(word.stretch * scale / _outlineEm)} 0 '
            '${fine(word.slant * size)} ${fine(-size)} ${fine(to.dx)} ${fine(to.dy)})"/>');
      }
      body.writeln('</g>');
    }
    body.writeln('</g>');
  }

  void _drawImage(ExportImage image, ui.Rect whole, ui.Rect clipped) {
    final clipId = addClip(clipped);
    final mime = _imageMime(image);
    final encoded = base64Encode(image.bytes);
    body.writeln(
      '<g clip-path="url(#$clipId)">'
      '<image href="data:$mime;base64,$encoded" '
      'x="${_n(whole.left)}" y="${_n(whole.top)}" '
      'width="${_n(whole.width)}" height="${_n(whole.height)}" '
      'preserveAspectRatio="none"/>'
      '</g>',
    );
  }

  void _writeStroke(ExportPage page, ExportStroke run, {required bool darkPaper}) {
    final mesh = page.mesh;
    final d = StringBuffer();
    if (run.outlineCount > 0 && mesh.outlineCounts.isNotEmpty) {
      final points = mesh.outlinePoints;
      final counts = mesh.outlineCounts;
      var floatIdx = run.outlinePointStart;
      final contourEnd = math.min(run.outlineStart + run.outlineCount, counts.length);
      for (var c = run.outlineStart; c < contourEnd; c++) {
        final n = counts[c];
        if (n < 3 || floatIdx + n * 2 > points.length) {
          floatIdx += n * 2;
          continue;
        }
        if (d.isNotEmpty) d.write(' ');
        d
          ..write('M ')
          ..write(_n(points[floatIdx]))
          ..write(' ')
          ..write(_n(points[floatIdx + 1]));
        for (var i = 1; i < n; i++) {
          final p = floatIdx + i * 2;
          d
            ..write(' L ')
            ..write(_n(points[p]))
            ..write(' ')
            ..write(_n(points[p + 1]));
        }
        d.write(' Z');
        floatIdx += n * 2;
      }
    } else {
      final v = mesh.vertices;
      final end = math.min(run.indexStart + run.indexCount, mesh.indices.length);
      for (var i = run.indexStart; i + 2 < end; i += 3) {
        final a = mesh.indices[i] * 2;
        final b = mesh.indices[i + 1] * 2;
        final c = mesh.indices[i + 2] * 2;
        final cross = (v[b] - v[a]) * (v[c + 1] - v[a + 1]) - (v[b + 1] - v[a + 1]) * (v[c] - v[a]);
        if (cross == 0 || !cross.isFinite) continue;
        final (p, q) = cross > 0 ? (b, c) : (c, b);
        if (d.isNotEmpty) d.write(' ');
        d
          ..write('M ')
          ..write(_n(v[a]))
          ..write(' ')
          ..write(_n(v[a + 1]))
          ..write(' L ')
          ..write(_n(v[p]))
          ..write(' ')
          ..write(_n(v[p + 1]))
          ..write(' L ')
          ..write(_n(v[q]))
          ..write(' ')
          ..write(_n(v[q + 1]))
          ..write(' Z');
      }
    }
    if (d.isEmpty) return;

    final String styleAttrs;
    if (!run.highlighter) {
      styleAttrs = _fillAttrs(run.color);
    } else if (darkPaper) {
      final alpha = (overlap == HighlighterOverlap.blend ? 96 : 112) / 255;
      styleAttrs = ' fill="${_hex(run.color)}" fill-opacity="${_n(alpha)}"';
    } else {
      final mode = overlap == HighlighterOverlap.blend ? 'darken' : 'multiply';
      final tint = highlighterInk(run.color).toARGB32();
      styleAttrs = ' fill="${_hex(tint)}" style="mix-blend-mode:$mode"';
    }
    body.writeln('<path$styleAttrs fill-rule="nonzero" d="$d"/>');
  }
}

String _imageMime(ExportImage image) {
  final b = image.bytes;
  if (image.jpeg || (b.length >= 2 && b[0] == 0xFF && b[1] == 0xD8)) return 'image/jpeg';
  if (b.length >= 8 && b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) return 'image/png';
  if (b.length >= 12 &&
      b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x45 &&
      b[10] == 0x42 &&
      b[11] == 0x50) {
    return 'image/webp';
  }
  return 'image/png';
}

String _hex(int argb) => '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

String _fillAttrs(int argb) {
  final a = (argb >>> 24) & 0xFF;
  if (a >= 255) return ' fill="${_hex(argb)}"';
  return ' fill="${_hex(argb)}" fill-opacity="${_n(a / 255)}"';
}

String _strokeAttrs(int argb, double width, {ui.StrokeCap cap = ui.StrokeCap.butt}) {
  final a = (argb >>> 24) & 0xFF;
  final opacity = a < 255 ? ' stroke-opacity="${_n(a / 255)}"' : '';
  final capAttr = cap == ui.StrokeCap.round ? ' stroke-linecap="round"' : '';
  return ' fill="none" stroke="${_hex(argb)}" stroke-width="${_n(width)}"$opacity$capAttr';
}

String _n(double value) {
  if (!value.isFinite) return '0';
  final thousandths = (value * 1000).round();
  if (thousandths == 0) return '0';
  final sign = thousandths < 0 ? '-' : '';
  final magnitude = thousandths.abs();
  final whole = magnitude ~/ 1000;
  final fraction = magnitude % 1000;
  if (fraction == 0) return '$sign$whole';
  var digits = fraction.toString().padLeft(3, '0');
  while (digits.endsWith('0')) {
    digits = digits.substring(0, digits.length - 1);
  }
  return '$sign$whole.$digits';
}

class _SvgCanvas implements ui.Canvas {
  _SvgCanvas(this._body, this._addClip, ui.Rect clip) : _clip = clip;

  final StringBuffer _body;
  final String Function(ui.Rect rect) _addClip;
  ui.Rect _clip;
  double _k = 1;
  double _dx = 0;
  double _dy = 0;
  int _openClips = 0;
  final _stack = <(double, double, double, ui.Rect, int)>[];

  ui.Offset _map(ui.Offset p) => ui.Offset(p.dx * _k + _dx, p.dy * _k + _dy);

  ui.Rect _mapRect(ui.Rect r) => ui.Rect.fromPoints(_map(r.topLeft), _map(r.bottomRight));

  void finish() {
    while (_openClips > 0) {
      _body.writeln('</g>');
      _openClips--;
    }
  }

  @override
  void save() {
    _stack.add((_k, _dx, _dy, _clip, _openClips));
    _openClips = 0;
  }

  @override
  void restore() {
    finish();
    if (_stack.isEmpty) return;
    final (k, dx, dy, clip, openClips) = _stack.removeLast();
    _k = k;
    _dx = dx;
    _dy = dy;
    _clip = clip;
    _openClips = openClips;
  }

  @override
  void translate(double dx, double dy) {
    _dx += dx * _k;
    _dy += dy * _k;
  }

  @override
  void scale(double sx, [double? sy]) {
    assert(sy == null || sy == sx, 'paper is only scaled evenly');
    _k *= sx;
  }

  @override
  void clipRect(ui.Rect rect, {ui.ClipOp clipOp = ui.ClipOp.intersect, bool doAntiAlias = true}) {
    _clip = _clip.intersect(_mapRect(rect));
    if (_clip.isEmpty) _clip = ui.Rect.zero;
    final id = _addClip(_clip);
    _body.writeln('<g clip-path="url(#$id)">');
    _openClips++;
  }

  @override
  void drawRect(ui.Rect rect, ui.Paint paint) {
    final stroke = paint.style == ui.PaintingStyle.stroke;
    final r = _mapRect(rect);
    final shown = stroke ? r : r.intersect(_clip);
    if (!shown.overlaps(_clip.inflate(1)) || shown.width < 0 || shown.height < 0) return;
    final argb = paint.color.toARGB32();
    final attrs = stroke
        ? _strokeAttrs(argb, math.max(paint.strokeWidth, 0) * _k)
        : _fillAttrs(argb);
    _body.writeln(
      '<rect x="${_n(shown.left)}" y="${_n(shown.top)}" '
      'width="${_n(shown.width)}" height="${_n(shown.height)}"$attrs/>',
    );
  }

  @override
  void drawLine(ui.Offset p1, ui.Offset p2, ui.Paint paint) {
    final width = math.max(paint.strokeWidth, 0) * _k;
    final cut = _cutLine(_map(p1), _map(p2), _clip.inflate(width));
    if (cut == null) return;
    final attrs = _strokeAttrs(paint.color.toARGB32(), width, cap: paint.strokeCap);
    _body.writeln(
      '<line x1="${_n(cut.$1.dx)}" y1="${_n(cut.$1.dy)}" '
      'x2="${_n(cut.$2.dx)}" y2="${_n(cut.$2.dy)}"$attrs/>',
    );
  }

  @override
  void drawPoints(ui.PointMode pointMode, List<ui.Offset> points, ui.Paint paint) {
    final width = math.max(paint.strokeWidth, 0) * _k;
    final reach = _clip.inflate(width);
    final shown = [for (final p in points.map(_map)) if (reach.contains(p)) p];
    if (shown.isEmpty) return;
    final d = StringBuffer();
    for (final p in shown) {
      if (d.isNotEmpty) d.write(' ');
      d
        ..write('M ')
        ..write(_n(p.dx))
        ..write(' ')
        ..write(_n(p.dy))
        ..write(' h 0.001');
    }
    final attrs = _strokeAttrs(paint.color.toARGB32(), width, cap: ui.StrokeCap.round);
    _body.writeln('<path$attrs d="$d"/>');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Paper painting into an SVG does not support ${invocation.memberName}');
}

(ui.Offset, ui.Offset)? _cutLine(ui.Offset a, ui.Offset b, ui.Rect box) {
  var t0 = 0.0, t1 = 1.0;
  final d = b - a;
  for (final (p, q) in [
    (-d.dx, a.dx - box.left),
    (d.dx, box.right - a.dx),
    (-d.dy, a.dy - box.top),
    (d.dy, box.bottom - a.dy),
  ]) {
    if (p == 0) {
      if (q < 0) return null;
      continue;
    }
    final t = q / p;
    if (p < 0) {
      if (t > t1) return null;
      if (t > t0) t0 = t;
    } else {
      if (t < t0) return null;
      if (t < t1) t1 = t;
    }
  }
  return (a + d * t0, a + d * t1);
}
