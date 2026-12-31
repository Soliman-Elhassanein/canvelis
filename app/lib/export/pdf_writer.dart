import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart' show Alignment, BoxFit, applyBoxFit;

import '../canvas/render/highlighter.dart' show highlighterInk, translucentHighlighter;
import '../canvas/render/paper_painter.dart';
import '../settings.dart' show HighlighterOverlap;
import '../src/rust/api.dart' show PaperPattern, PaperSpecOut;
import '../src/rust/export.dart';
import 'export_canvas.dart';
import 'text_export.dart';

enum _Encoding { jpeg, rgba, flate }

class PdfImage {
  const PdfImage.jpeg(this.bytes, this.width, this.height, {required this.components}) : _encoding = _Encoding.jpeg;
  const PdfImage.rgba(this.bytes, this.width, this.height) : _encoding = _Encoding.rgba, components = 4;

  PdfImage.opaque(Uint8List pixels, this.width, this.height)
      : _encoding = _Encoding.flate, components = 3, bytes = _compressRgb(pixels);

  static Uint8List _compressRgb(Uint8List pixels) {
    final rgb = Uint8List(pixels.length ~/ 4 * 3);
    for (int i = 0, j = 0; i < pixels.length; i += 4) {
      rgb[j++] = pixels[i];
      rgb[j++] = pixels[i + 1];
      rgb[j++] = pixels[i + 2];
    }
    return Uint8List.fromList(ZLibCodec(level: 6).encode(rgb));
  }

  final Uint8List bytes;
  final int width;
  final int height;
  final _Encoding _encoding;
  final int components;
}

int? jpegComponents(Uint8List bytes) {
  if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  var i = 2;
  while (i + 9 < bytes.length) {
    if (bytes[i] != 0xFF) return null;
    final marker = bytes[i + 1];
    if (marker == 0xFF) {
      i++;
      continue;
    }
    final length = (bytes[i + 2] << 8) | bytes[i + 3];
    final frame = marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC;
    if (frame) return bytes[i + 9];
    i += 2 + length;
  }
  return null;
}

bool jpegFitsPdf(Uint8List bytes) => switch (jpegComponents(bytes)) { 1 || 3 => true, _ => false };

Uint8List writePdf(
  ExportGeometry geometry, {
  required HighlighterOverlap overlap,
  Map<int, PdfImage> images = const {},
  ExportTexts texts = const ExportTexts(),
}) {
  final file = _PdfFile();
  final catalog = file.reserve();
  final pages = file.reserve();
  final imageRefs = {for (final entry in images.entries) entry.key: file.image(entry.value)};
  final fonts = {for (final part in texts.fonts) part.font: _PdfFont(file, part)};
  final kids = [
    for (final page in geometry.pages)
      _PageWriter(file, page, geometry.unitPerPx, overlap, images, imageRefs, texts, fonts).write(pages),
  ];
  for (final font in fonts.values) {
    font.finish();
  }
  file.set(pages, '<< /Type /Pages /Kids [${kids.map((id) => '$id 0 R').join(' ')}] /Count ${kids.length} >>');
  file.set(catalog, '<< /Type /Catalog /Pages $pages 0 R >>');
  final info = file.add('<< /Producer (Canvelis) >>');
  return file.finish(catalog, info);
}

/// Writes a minimal one-page PDF whose page is a single image.
///
/// [width] and [height] are the page size in PDF points; the image fills the
/// whole page. The image encoding (Flate RGB, Flate RGBA with SMask, or JPEG)
/// is selected by the [PdfImage] constructor that produced [image].
Uint8List writeImagePdf(PdfImage image, {required double width, required double height}) {
  final pageWidth = width.isFinite && width > 0 ? width : 1.0;
  final pageHeight = height.isFinite && height > 0 ? height : 1.0;
  final file = _PdfFile();
  final catalog = file.reserve();
  final pages = file.reserve();
  final imageRef = file.image(image);
  final content = file.stream('', latin1.encode('q ${_n(pageWidth)} 0 0 ${_n(pageHeight)} 0 0 cm /Im0 Do Q\n'));
  final page = file.add('<< /Type /Page /Parent $pages 0 R /MediaBox [0 0 ${_n(pageWidth)} ${_n(pageHeight)}] '
      '/Resources << /XObject << /Im0 $imageRef 0 R >> >> /Contents $content 0 R >>');
  file.set(pages, '<< /Type /Pages /Kids [$page 0 R] /Count 1 >>');
  file.set(catalog, '<< /Type /Catalog /Pages $pages 0 R >>');
  final info = file.add('<< /Producer (Canvelis) >>');
  return file.finish(catalog, info);
}

class _PdfFile {
  final _objects = <Uint8List?>[];

  int reserve() {
    _objects.add(null);
    return _objects.length;
  }

  void set(int id, String body) => _objects[id - 1] = latin1.encode(body);

  int add(String body) {
    final id = reserve();
    set(id, body);
    return id;
  }

  int stream(String entries, Uint8List data, {bool compress = true, int? id}) {
    final bytes = compress ? Uint8List.fromList(ZLibCodec(level: 6).encode(data)) : data;
    final filter = compress ? ' /Filter /FlateDecode' : '';
    final head = latin1.encode('<< $entries /Length ${bytes.length}$filter >>\nstream\n');
    final body = BytesBuilder(copy: false)
      ..add(head)
      ..add(bytes)
      ..add(latin1.encode('\nendstream'));
    final target = id ?? reserve();
    _objects[target - 1] = body.takeBytes();
    return target;
  }

  int image(PdfImage image) {
    final size = '/Type /XObject /Subtype /Image /Width ${image.width} /Height ${image.height} /BitsPerComponent 8';
    if (image._encoding == _Encoding.flate) {
      return stream('$size /ColorSpace /DeviceRGB /Filter /FlateDecode', image.bytes, compress: false);
    }
    if (image._encoding == _Encoding.jpeg) {
      final space = image.components == 1 ? '/DeviceGray' : '/DeviceRGB';
      return stream('$size /ColorSpace $space /Filter /DCTDecode', image.bytes, compress: false);
    }
    final pixels = image.width * image.height;
    final rgb = Uint8List(pixels * 3);
    final alpha = Uint8List(pixels);
    var opaque = true;
    for (var p = 0; p < pixels; p++) {
      rgb[p * 3] = image.bytes[p * 4];
      rgb[p * 3 + 1] = image.bytes[p * 4 + 1];
      rgb[p * 3 + 2] = image.bytes[p * 4 + 2];
      alpha[p] = image.bytes[p * 4 + 3];
      if (alpha[p] != 255) opaque = false;
    }
    final mask = opaque
        ? ''
        : ' /SMask ${stream('/Type /XObject /Subtype /Image /Width ${image.width} /Height ${image.height} '
            '/BitsPerComponent 8 /ColorSpace /DeviceGray', alpha)} 0 R';
    return stream('$size /ColorSpace /DeviceRGB$mask', rgb);
  }

  Uint8List finish(int root, int info) {
    final out = BytesBuilder(copy: false);
    final offsets = <int>[];
    out.add(latin1.encode('%PDF-1.4\n%âãÏÓ\n'));
    for (var i = 0; i < _objects.length; i++) {
      offsets.add(out.length);
      out
        ..add(latin1.encode('${i + 1} 0 obj\n'))
        ..add(_objects[i] ?? latin1.encode('null'))
        ..add(latin1.encode('\nendobj\n'));
    }
    final xref = out.length;
    final table = StringBuffer('xref\n0 ${_objects.length + 1}\n0000000000 65535 f \n');
    for (final offset in offsets) {
      table.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
    }
    table.write('trailer\n<< /Size ${_objects.length + 1} /Root $root 0 R /Info $info 0 R >>\n');
    table.write('startxref\n$xref\n%%EOF\n');
    out.add(latin1.encode(table.toString()));
    return out.takeBytes();
  }
}

class _PdfFont {
  _PdfFont(this.file, this.part) : id = file.reserve();

  final _PdfFile file;
  final FontPart part;
  final int id;
  final _codes = <(int, String, double), int>{};

  String get name => 'F${part.font}';

  int code(int glyph, String text, double width) =>
      _codes.putIfAbsent((glyph, text, width), () => _codes.length + 1);

  void finish() {
    if (_codes.isEmpty) return;
    final glyphs = Uint8List(_codes.length * 2 + 2);
    final map = StringBuffer('/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n/CMapType 2 def\n'
        '/CMapName /Canvelis def\n1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n');
    final widths = StringBuffer();
    final entries = _codes.entries.toList();
    for (var from = 0; from < entries.length; from += 100) {
      final some = entries.skip(from).take(100).where((entry) => entry.key.$2.isNotEmpty);
      map.write('${some.length} beginbfchar\n');
      for (final MapEntry(key: (_, text, _), value: code) in some) {
        map.write('<${_hex(code)}> <${text.codeUnits.map(_hex).join()}>\n');
      }
      map.write('endbfchar\n');
    }
    for (final MapEntry(key: (glyph, _, width), value: code) in entries) {
      glyphs[code * 2] = glyph >> 8;
      glyphs[code * 2 + 1] = glyph & 0xFF;
      widths.write('${_n(width * 1000)} ');
    }
    map.write('endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n');
    final title = 'CNVLIS+Canvelis${part.font}';
    final bounds = part.bounds.map((side) => _n(side * 1000)).join(' ');
    final program = file.stream('/Length1 ${part.file.length}', part.file);
    final descriptor = file.add('<< /Type /FontDescriptor /FontName /$title /Flags 4 /FontBBox [$bounds] /ItalicAngle 0 '
        '/Ascent ${_n(part.ascent * 1000)} /Descent ${_n(part.descent * 1000)} /CapHeight ${_n(part.ascent * 1000)} /StemV 80 '
        '/FontFile2 $program 0 R >>');
    final shapes = file.add('<< /Type /Font /Subtype /CIDFontType2 /BaseFont /$title '
        '/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor $descriptor 0 R '
        '/DW 0 /W [1 [$widths]] /CIDToGIDMap ${file.stream('', glyphs)} 0 R >>');
    file.set(id, '<< /Type /Font /Subtype /Type0 /BaseFont /$title /Encoding /Identity-H /DescendantFonts [$shapes 0 R] '
        '/ToUnicode ${file.stream('', latin1.encode(map.toString()))} 0 R >>');
  }
}

String _hex(int unit) => unit.toRadixString(16).padLeft(4, '0');

class _PageWriter {
  _PageWriter(this.file, this.page, this.unitPerPx, this.overlap, this.images, this.imageRefs, this.texts, this.fonts);

  final _PdfFile file;
  final ExportPage page;
  final double unitPerPx;
  final HighlighterOverlap overlap;
  final Map<int, PdfImage> images;
  final Map<int, int> imageRefs;
  final ExportTexts texts;
  final Map<int, _PdfFont> fonts;
  final _used = <int>{};
  final _states = <String, String>{};
  final _xobjects = <String, int>{};

  int write(int parent) {
    final ops = _Ops()..raw('1 0 0 -1 0 ${_n(page.height)} cm\n');
    if (page.desk case final color?) _desk(ops, color);
    if (page.infinitePaper case final paper?) _infinitePaper(ops, paper);
    _fadedOverflow(ops);
    for (var i = 0; i < page.sheets.length; i++) {
      _sheet(ops, i);
    }
    _layer(ops, null, ui.Rect.fromLTWH(0, 0, page.width, page.height));
    final resources = _resources();
    final content = file.stream('', ops.bytes());
    return file.add('<< /Type /Page /Parent $parent 0 R /MediaBox [0 0 ${_n(page.width)} ${_n(page.height)}] '
        '/Resources $resources /Contents $content 0 R >>');
  }

  String _resources() {
    final states = _states.entries.map((e) => '/${e.value} ${e.key}').join(' ');
    final objects = _xobjects.entries.map((e) => '/${e.key} ${e.value} 0 R').join(' ');
    final faces = _used.map((font) => '/${fonts[font]!.name} ${fonts[font]!.id} 0 R').join(' ');
    return '<< /ExtGState << $states >> /XObject << $objects >>${faces.isEmpty ? '' : ' /Font << $faces >>'} >>';
  }

  String _state({double fill = 1, double line = 1, String blend = 'Normal'}) {
    final key = '<< /Type /ExtGState /ca ${_n(fill)} /CA ${_n(line)} /BM /$blend >>';
    return _states.putIfAbsent(key, () => 'G${_states.length}');
  }

  bool _darkPaper(int? sheet) {
    final paper = sheet == null ? page.infinitePaper?.paper : page.sheets[sheet].paper;
    return paper != null && isDarkPaper(paper.paperColor);
  }

  void _desk(_Ops ops, int color) {
    ops
      ..fill(color)
      ..raw('0 0 ${_n(page.width)} ${_n(page.height)} re f\n');
  }

  void _infinitePaper(_Ops ops, ExportInfinitePaper paper) {
    final canvas = _PdfCanvas(ops, _state, ui.Rect.fromLTWH(0, 0, page.width, page.height))
      ..save()
      ..scale(unitPerPx);
    paintInfinitePaper(
      canvas,
      ui.Size(page.width / unitPerPx, page.height / unitPerPx),
      paper.paper,
      paper.pattern,
    );
    canvas.restore();
  }

  void _fadedOverflow(_Ops ops) {
    for (var i = 0; i < page.sheets.length; i++) {
      if (page.strokes.any((run) => run.overflow && run.sheet == i) ||
          page.embeds.any((embed) => embed.overflow && embed.sheet == i)) {
        _fadedSheet(ops, i);
      }
    }
  }

  void _fadedSheet(_Ops ops, int sheet) {
    final form = _Ops();
    _layer(form, sheet, ui.Rect.fromLTWH(0, 0, page.width, page.height), overflow: true);
    final id = file.reserve();
    final name = 'Fx${_xobjects.length}';
    _xobjects[name] = id;
    ops.raw('q /${_state(fill: 0.32, line: 0.32)} gs /$name Do Q\n');
    file.stream(
      '/Type /XObject /Subtype /Form /BBox [0 0 ${_n(page.width)} ${_n(page.height)}] '
      '/Group << /S /Transparency >> /Resources ${_resources()}',
      form.bytes(),
      id: id,
    );
  }

  void _sheet(_Ops ops, int index) {
    final sheet = page.sheets[index];
    final rect = ui.Rect.fromLTRB(sheet.left, sheet.top, sheet.right, sheet.bottom);
    final pageRect = ui.Rect.fromLTWH(0, 0, page.width, page.height);
    final visible = rect.intersect(pageRect);
    if (visible.isEmpty) return;
    final dark = isDarkPaper(sheet.paper.paperColor);
    ops
      ..raw('q\n')
      ..rect(visible)
      ..raw('W n\n');
    final px = ui.Rect.fromLTRB(rect.left / unitPerPx, rect.top / unitPerPx, rect.right / unitPerPx,
        rect.bottom / unitPerPx);
    final canvas = _PdfCanvas(ops, _state, visible)
      ..save()
      ..scale(unitPerPx);
    paintPagePaper(
      canvas,
      px,
      sheet.paper,
      pageWidthMm: sheet.widthMm,
      pageHeightMm: sheet.heightMm,
      cullRect: ui.Rect.fromLTWH(0, 0, page.width / unitPerPx, page.height / unitPerPx),
    );
    canvas.restore();
    _image(ops, sheet.paper, rect, visible);
    _layer(ops, index, visible);
    ops.raw('Q\n');
    if (sheet.edge) {
      ops
        ..stroke(pageEdgeColor(darkPaper: dark).toARGB32())
        ..raw('${_n(unitPerPx)} w\n')
        ..rect(rect.intersect(pageRect.inflate(unitPerPx)))
        ..raw('S\n');
    }
  }

  void _image(_Ops ops, PaperSpecOut paper, ui.Rect rect, ui.Rect visible) {
    final id = paper.imageAssetId;
    if (paper.pattern != PaperPattern.customImage || id == null) return;
    final image = images[id];
    if (image == null) return;
    final size = ui.Size(image.width.toDouble(), image.height.toDouble());
    final fitted = applyBoxFit(paper.imageCoverFit ? BoxFit.cover : BoxFit.contain, size, rect.size);
    final source = Alignment.center.inscribe(fitted.source, ui.Offset.zero & size);
    final target = Alignment.center.inscribe(fitted.destination, rect);
    if (source.isEmpty || target.isEmpty) return;
    final k = target.width / source.width;
    final whole = ui.Rect.fromLTWH(target.left - source.left * k, target.top - source.top * k,
        size.width * k, size.height * k);
    _drawImage(ops, id, whole, target.intersect(visible));
  }

  void _layer(_Ops ops, int? sheet, ui.Rect visible, {bool overflow = false}) {
    var next = 0;
    void strokesUntil(int stop) {
      while (next < stop && next < page.strokes.length) {
        final run = page.strokes[next++];
        if (run.sheet == sheet && (!overflow || run.overflow)) {
          _stroke(ops, run, darkPaper: _darkPaper(run.sheet));
        }
      }
    }

    for (final embed in page.embeds) {
      if (embed.sheet != sheet || (overflow && !embed.overflow)) continue;
      strokesUntil(embed.inkFrom);
      _embed(ops, embed, visible);
    }
    strokesUntil(page.strokes.length);
  }

  void _embed(_Ops ops, ExportEmbed embed, ui.Rect visible) {
    final rect = ui.Rect.fromLTRB(embed.left, embed.top, embed.right, embed.bottom);
    final clip = rect.intersect(visible);
    if (clip.isEmpty) return;
    if (embed.text != null || embed.page != null || embed.sound != null) {
      if (texts.of(embed) case final box?) _text(ops, box, rect.topLeft, rect.width / embed.pageWidth, visible);
      return;
    }
    if (embed.damaged || !imageRefs.containsKey(embed.assetId)) {
      ops
        ..fill(0xFFBDBDBD)
        ..rect(clip)
        ..raw('f\n');
    } else {
      _drawImage(ops, embed.assetId, rect, clip);
    }
  }

  void _text(_Ops ops, TextBoxOut box, ui.Offset at, double scale, ui.Rect visible) {
    ui.Offset place(ui.Offset point) => at + point * scale;
    ops
      ..raw('q\n')
      ..rect(visible)
      ..raw('W n\n1 J 1 j\n');
    for (final shape in box.shapes) {
      final argb = shape.color.toARGB32();
      final stroked = shape.stroke > 0;
      stroked ? ops.stroke(argb) : ops.fill(argb);
      ops.raw('/${_state(fill: shape.color.a, line: shape.color.a)} gs\n');
      if (stroked) ops.raw('${fine(shape.stroke * scale)} w\n');
      for (final (step, to) in pathOf(shape)) {
        final points = to.map(place).map((point) => '${fine(point.dx)} ${fine(point.dy)} ').join();
        ops.raw('$points${const {'M': 'm', 'L': 'l', 'C': 'c', 'Z': 'h'}[step]}\n');
      }
      ops.raw(stroked ? 'S\n' : 'f\n');
    }
    for (final (:assetId, place: area) in box.images) {
      if (!imageRefs.containsKey(assetId)) continue;
      final whole = place(area.topLeft) & area.size * scale;
      final clip = whole.intersect(visible);
      if (clip.isEmpty) continue;
      ops.raw('/${_state()} gs\n');
      _drawImage(ops, assetId, whole, clip);
    }
    for (final word in box.words) {
      if (word.picture case (:final id, place: final area)) {
        final whole = place(area.topLeft) & area.size * scale;
        ops.raw('/${_state()} gs\n');
        _drawImage(ops, id, whole, whole);
        _unseen(ops, word, place, scale);
        continue;
      }
      if (word.shaped.glyphs.isEmpty) continue;
      ops
        ..fill(word.color.toARGB32())
        ..raw('/${_state(fill: word.color.a)} gs\nBT\n');
      _word(ops, word, place, scale);
      ops.raw('ET\n');
    }
    ops.raw('Q\n');
  }

  void _word(_Ops ops, TextWordOut word, ui.Offset Function(ui.Offset) place, double scale) {
    final letters = word.letters;
    final heads = <int, WordGlyph>{};
    for (final glyph in word.shaped.glyphs) {
      heads.update(glyph.letter, (head) => glyph.advance > head.advance ? glyph : head, ifAbsent: () => glyph);
    }
    WordGlyph? last;
    var pen = 0.0;
    for (final glyph in word.shaped.glyphs) {
      final font = fonts[glyph.font]!;
      _used.add(glyph.font);
      final text = identical(heads[glyph.letter], glyph) ? letters[glyph.letter]! : '';
      final whole = [for (final rune in text.runes) String.fromCharCode(rune)];
      final split = word.fromRight && whole.length > 1;
      final code = font.code(glyph.glyph, split ? whole.first : text, glyph.advance);
      if (last == null || last.font != glyph.font || last.y != glyph.y) {
        if (last != null) ops.raw('] TJ\n');
        final to = place(ui.Offset(word.place.left + glyph.x * word.stretch, word.baseline - glyph.y * word.size));
        ops.raw('/${font.name} 1 Tf ${fine(word.stretch * scale)} 0 ${fine(word.slant * word.size * scale)} '
            '${fine(-word.size * scale)} ${fine(to.dx)} ${fine(to.dy)} Tm [');
      } else if ((pen - glyph.x).abs() > 0.0005) {
        ops.raw('${_n((pen - glyph.x) * 1000)} ');
      }
      ops.raw('<${[
        if (split) for (final letter in whole.skip(1).toList().reversed) _hex(font.code(font.part.blank, letter, 0)),
        _hex(code),
      ].join()}>');
      pen = glyph.x + glyph.advance;
      last = glyph;
    }
    ops.raw('] TJ\n');
  }

  void _unseen(_Ops ops, TextWordOut word, ui.Offset Function(ui.Offset) place, double scale) {
    final font = fonts[0]!;
    _used.add(0);
    final letters = [for (final letter in word.text.runes) String.fromCharCode(letter)];
    final to = place(ui.Offset(word.place.left, word.baseline));
    ops.raw('BT /${font.name} 1 Tf ${fine(word.place.width / letters.length * scale)} 0 0 ${fine(-word.size * scale)} '
        '${fine(to.dx)} ${fine(to.dy)} Tm <${[
          for (final letter in word.fromRight ? letters.reversed : letters) _hex(font.code(font.part.blank, letter, 1)),
        ].join()}> Tj ET\n');
  }

  void _drawImage(_Ops ops, int id, ui.Rect whole, ui.Rect clip) {
    final ref = imageRefs[id];
    if (ref == null || clip.isEmpty) return;
    final name = 'Im$id';
    _xobjects[name] = ref;
    ops
      ..raw('q\n')
      ..rect(clip)
      ..raw('W n\n${_n(whole.width)} 0 0 ${_n(-whole.height)} ${_n(whole.left)} ${_n(whole.bottom)} cm /$name Do Q\n');
  }

  void _stroke(_Ops ops, ExportStroke run, {required bool darkPaper}) {
    final mesh = page.mesh;
    ops.raw('q\n');
    if (!run.highlighter) {
      ops
        ..fill(run.color)
        ..raw('/${_state(fill: (run.color >>> 24) / 255)} gs\n');
    } else if (translucentHighlighter(run.color, darkPaper: darkPaper, overlap: overlap, vectorExport: true) case final ink?) {
      ops
        ..fill(ink)
        ..raw('/${_state(fill: (ink >>> 24) / 255)} gs\n');
    } else {
      ops
        ..fill(highlighterInk(run.color).toARGB32())
        ..raw('/${_state(blend: overlap == HighlighterOverlap.blend ? 'Darken' : 'Multiply')} gs\n');
    }
    final v = mesh.vertices;
    final end = run.indexStart + run.indexCount;
    for (var i = run.indexStart; i + 2 < end; i += 3) {
      final a = mesh.indices[i] * 2, b = mesh.indices[i + 1] * 2, c = mesh.indices[i + 2] * 2;
      final cross = (v[b] - v[a]) * (v[c + 1] - v[a + 1]) - (v[b + 1] - v[a + 1]) * (v[c] - v[a]);
      if (cross == 0 || !cross.isFinite) continue;
      final (p, q) = cross > 0 ? (b, c) : (c, b);
      ops
        ..point(v[a], v[a + 1], 'm')
        ..point(v[p], v[p + 1], 'l')
        ..point(v[q], v[q + 1], 'l')
        ..raw('h\n');
    }
    ops.raw('f\nQ\n');
  }
}

class _Ops {
  final _text = StringBuffer();

  void raw(String text) => _text.write(text);

  void point(double x, double y, String op) {
    _text
      ..write(_n(x))
      ..write(' ')
      ..write(_n(y))
      ..write(' ')
      ..write(op)
      ..write('\n');
  }

  void rect(ui.Rect r) => raw('${_n(r.left)} ${_n(r.top)} ${_n(r.width)} ${_n(r.height)} re\n');

  void fill(int argb) => raw('${_rgb(argb)} rg\n');

  void stroke(int argb) => raw('${_rgb(argb)} RG\n');

  Uint8List bytes() => latin1.encode(_text.toString());
}

String _rgb(int argb) =>
    [16, 8, 0].map((shift) => _n(((argb >> shift) & 0xFF) / 255)).join(' ');

const _n = exportNumber;

class _PdfCanvas extends ExportCanvas {
  _PdfCanvas(this._ops, this._state, super.initialClip);

  final _Ops _ops;
  final String Function({double fill, double line, String blend}) _state;

  void _paint(ui.Paint paint, {required bool stroke}) {
    final argb = paint.color.toARGB32();
    stroke ? _ops.stroke(argb) : _ops.fill(argb);
    final alpha = paint.color.a;
    _ops.raw('/${alpha < 1 ? _state(fill: alpha, line: alpha) : _state()} gs\n');
    if (stroke) _ops.raw('${_n(math.max(paint.strokeWidth, 0) * scaleFactor)} w\n');
  }

  @override
  void save() {
    super.save();
    _ops.raw('q\n');
  }

  @override
  void restore() {
    if (!hasSavedState) return;
    super.restore();
    _ops.raw('Q\n');
  }

  @override
  void writeClip(ui.Rect rect) {
    _ops
      ..rect(rect)
      ..raw('W n\n');
  }

  @override
  void writeRect(ui.Rect shown, ui.Paint paint, bool stroke) {
    _paint(paint, stroke: stroke);
    _ops
      ..rect(shown)
      ..raw(stroke ? 'S\n' : 'f\n');
  }

  @override
  void drawLine(ui.Offset p1, ui.Offset p2, ui.Paint paint) {
    final cut = cutLine(p1, p2, paint.strokeWidth * scaleFactor);
    if (cut == null) return;
    _paint(paint, stroke: true);
    _ops
      ..raw(paint.strokeCap == ui.StrokeCap.round ? '1 J\n' : '0 J\n')
      ..point(cut.$1.dx, cut.$1.dy, 'm')
      ..point(cut.$2.dx, cut.$2.dy, 'l')
      ..raw('S\n');
  }

  @override
  void drawPoints(ui.PointMode pointMode, List<ui.Offset> points, ui.Paint paint) {
    final shown = visiblePoints(points, paint.strokeWidth * scaleFactor);
    if (shown.isEmpty) return;
    _paint(paint, stroke: true);
    _ops.raw('1 J\n');
    for (final p in shown) {
      _ops
        ..point(p.dx, p.dy, 'm')
        ..point(p.dx, p.dy, 'l');
    }
    _ops.raw('S\n');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Paper painting into a PDF does not support ${invocation.memberName}');
}
