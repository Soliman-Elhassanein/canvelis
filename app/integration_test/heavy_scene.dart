import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/settings.dart' show PaperPalette;
import 'package:canvelis/src/rust/api.dart' as core;

import 'stroke_feeder.dart';

enum HeavySpace { endless, pages }

enum HeavyPart { highlighters, ink, images, pdfs, website }

class HeavySize {
  const HeavySize({required this.strokes, required this.highlighters, required this.images, required this.pdfPages});

  static const full = HeavySize(strokes: 30000, highlighters: 500, images: 20, pdfPages: 10);
  static const small = HeavySize(strokes: 900, highlighters: 30, images: 4, pdfPages: 2);

  final int strokes;
  final int highlighters;
  final int images;
  final int pdfPages;

  Map<String, Object?> toJson() =>
      {'strokes': strokes, 'highlighters': highlighters, 'images': images, 'pdf_pages': pdfPages, 'ink_zooms': _inkZooms, 'screens_of_ink': [for (final panes in _panes) panes * panes]};
}

typedef HeavyEmbeds = ({List<int> images, List<int> pdfs, int? website, int? visual});

const _visual = '''
<body style="margin:0;background:#1848ce">
<script>
onpointerdown = () => document.body.style.background = '#ce4818';
</script>
</body>''';

const heavySeed = 173;
const heavyPdf = 'heavy.pdf';
final _inkZooms = [1.0, math.sqrt(10), 10.0];
const _panes = [1, 3, 5];
const _fill = 0.9;
const _penColors = [0xFF202020, 0xFF1565C0, 0xFFC62828, 0xFF2E7D32];
const _highlighterColors = [0xFFFFEB3B, 0xFF38BDF8, 0xFFF472B6];

const inkOnly = ui.Rect.fromLTRB(0.03, 0.74, 0.5, 0.97);

core.FrameOut _frame(ui.Size viewport) =>
    core.frame(width: viewport.width, height: viewport.height, frameIntervalUs: BigInt.zero);

ui.Rect _pageRect(core.FrameOut frame) {
  final [left, top, right, bottom] = frame.pages.firstWhere((page) => page.pageNumber == 1).rectScreen;
  return ui.Rect.fromLTRB(left, top, right, bottom);
}

ui.Rect goHome(HeavySpace space, ui.Size viewport) {
  _frame(viewport);
  core.home();
  return homeIn(space, viewport, _frame(viewport));
}

ui.Rect homeIn(HeavySpace space, ui.Size viewport, core.FrameOut frame) => switch (space) {
  HeavySpace.endless => ui.Rect.fromCenter(
    center: viewport.center(ui.Offset.zero),
    width: viewport.width * _fill,
    height: viewport.height * _fill,
  ),
  HeavySpace.pages => _pageRect(frame),
};

ui.Rect partOf(ui.Rect whole, ui.Rect part) => ui.Rect.fromLTRB(
  whole.left + part.left * whole.width,
  whole.top + part.top * whole.height,
  whole.left + part.right * whole.width,
  whole.top + part.bottom * whole.height,
);

void _emptyCanvas(HeavySpace space, ui.Size viewport) {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  if (space == HeavySpace.endless) return;
  const mmPerPixel = 25.4 / 96;
  core.newConfiguredCanvas(
    config: core.NewCanvasConfig(
      spaceKind: core.SpaceKind.pages,
      pageWidthMm: viewport.width * _fill * mmPerPixel,
      pageHeightMm: viewport.height * _fill * mmPerPixel,
      infiniteZoom: true,
      defaultPaper: PaperPalette.defaultPaperSpec,
      cover: const core.CoverSpecOut(hasCover: false, showTitle: false),
      assets: const [],
    ),
  );
  for (var i = 0; i < 3; i++) {
    core.addPage(afterActive: false);
  }
}

Future<Uint8List> buildInk(
  HeavySpace space,
  HeavySize size,
  ui.Size viewport, {
  required bool ink,
  required bool highlighters,
}) async {
  _emptyCanvas(space, viewport);
  if (ink) _drawInk(space, size, viewport, highlighters: highlighters);
  return core.saveDocument(canvasId: List.generate(16, (i) => i + 1));
}

void _drawInk(HeavySpace space, HeavySize size, ui.Size viewport, {required bool highlighters}) {
  final feeder = StrokeFeeder(heavySeed);
  final screens = _panes.fold(0, (sum, panes) => sum + panes * panes);
  var screen = 0;
  for (final (level, zoom) in _inkZooms.indexed) {
    final random = math.Random(heavySeed + level);
    final panes = _panes[level] * _panes[level];
    for (var pane = 0; pane < panes; pane++, screen++) {
      final middle = ui.Offset((pane % _panes[level] + 0.5) / _panes[level], (pane ~/ _panes[level] + 0.5) / _panes[level]);
      final whole = _zoomInto(space, viewport, middle, zoom);
      int share(int count) => count * (screen + 1) ~/ screens - count * screen ~/ screens;

      final area = ui.Rect.fromCenter(
        center: partOf(whole, middle & ui.Size.zero).topLeft,
        width: viewport.width * _fill,
        height: viewport.height * _fill,
      ).intersect(whole).deflate(24);
      core.setTool(tool: core.Tool.draw);
      for (final (i, spot) in _lines(area, share(size.strokes - size.highlighters), 2.2).indexed) {
        core.setPenStyle(color: _penColors[i ~/ 40 % _penColors.length], widthPx: 1.6 + i ~/ 40 % 3 * 0.5);
        feeder.draw(_curve(random, spot,
            length: 14 + random.nextDouble() * 22, height: 4 + random.nextDouble() * 9, count: 8 + random.nextInt(17)));
      }
      core.setTool(tool: core.Tool.highlight);
      for (final (i, spot) in _lines(area, share(size.highlighters), 6).indexed) {
        core.setHighlighterStyle(color: _highlighterColors[i % _highlighterColors.length], widthPx: 16);
        final points = _curve(random, spot, length: 120 + random.nextDouble() * 180, height: 6, count: 24);
        if (highlighters) feeder.draw(points);
      }
    }
  }
  goHome(space, viewport);
}

List<ui.Rect> _lines(ui.Rect area, int count, double shape) {
  if (count == 0) return const [];
  final across = math.max(1, math.sqrt(count * area.width / area.height / shape).round());
  final down = (count / across).ceil();
  final spot = ui.Size(area.width / across, area.height / down);
  return [
    for (var i = 0; i < count; i++) area.topLeft + ui.Offset(i % across * spot.width, i ~/ across * spot.height) & spot,
  ];
}

ui.Rect _zoomInto(HeavySpace space, ui.Size viewport, ui.Offset middle, double zoom) {
  final home = goHome(space, viewport);
  if (zoom == 1) return home;
  final at = partOf(home, middle & ui.Size.zero).topLeft;
  final center = viewport.center(ui.Offset.zero);
  final fixed = (at * zoom - center) / (zoom - 1);
  core.zoomAt(x: fixed.dx, y: fixed.dy, factor: zoom);
  return switch (space) {
    HeavySpace.endless => (fixed + (home.topLeft - fixed) * zoom) & (home.size * zoom),
    HeavySpace.pages => _pageRect(_frame(viewport)),
  };
}

List<(double, double, double)> _curve(math.Random random, ui.Rect area,
    {required double length, required double height, required int count}) {
  final left = area.left + random.nextDouble() * math.max(0, area.width - length);
  final top = area.top + random.nextDouble() * area.height;
  final turns = 3 + random.nextDouble() * 9;
  final phase = random.nextDouble() * math.pi * 2;
  return [
    for (var i = 0; i < count; i++)
      if (i / (count - 1) case final along)
        (
          left + along * length + height * 0.3 * math.cos(along * turns + phase),
          top + height * math.sin(along * turns + phase),
          0.3 + 0.6 * math.sin(along * math.pi),
        ),
  ];
}

Future<HeavyEmbeds> addEmbeds(
  HeavySpace space,
  HeavySize size,
  ui.Size viewport, {
  required String folder,
  required String site,
  required Set<HeavyPart> without,
}) async {
  final home = goHome(space, viewport);
  ui.Rect at(double left, double top, double width, double shape) => ui.Rect.fromLTWH(
    home.left + left * home.width,
    home.top + top * home.height,
    width * home.width,
    width * home.width * shape,
  );
  var images = <int>[];
  if (!without.contains(HeavyPart.images)) {
    final ticket = core.beginAddImages();
    final items = <core.IntakeItem>[];
    for (var i = 0; i < size.images; i++) {
      final read = await core.intakeBytes(bytes: await _picture(i), budgetLeft: core.addBudget(ticket: ticket));
      items.add(read.item!);
    }
    images = core.addImages(ticket: ticket, items: items).added;
    if (images.length != size.images) throw StateError('${images.length} of ${size.images} images were added');
    for (final (i, id) in images.indexed) {
      _place(id, at(0.03 + i % 5 * 0.11, 0.06 + i ~/ 5 * 0.14, 0.13, 0.75));
    }
  }
  final pdfs = <int>[];
  if (!without.contains(HeavyPart.pdfs)) {
    Directory('$folder/PDFs').createSync(recursive: true);
    File('$folder/PDFs/$heavyPdf').writeAsBytesSync(heavyPdfBytes(size.pdfPages));
    for (var i = 0; i < size.pdfPages; i++) {
      final rect = at(0.57 + i % 5 * 0.078, 0.08 + i ~/ 5 * 0.24, 0.095, math.sqrt2);
      final shown = [rect.left, rect.top, rect.width, rect.height];
      final id = core.addPdf(name: 'Page ${i + 1}', original: false, link: heavyPdf, pages: [(i, 1)], rect: shown);
      if (id == null || !core.pinEmbed(id: id, shown: shown)) throw StateError('PDF page ${i + 1} was not added');
      pdfs.add(id);
    }
  }
  int? website;
  if (!without.contains(HeavyPart.website)) {
    final rect = at(0.62, 0.66, 0.26, 0.62);
    final shown = [rect.left, rect.top, rect.width, rect.height];
    website = core.addWeb(name: 'Clip', address: site, rect: shown);
    if (website == null || !core.pinWeb(id: website, shown: shown, width: 480, png: await _picture(99))) {
      throw StateError('the website was not added');
    }
  }
  int? visual;
  if (Platform.isLinux) {
    final rect = at(0.37, 0.57, 0.15, 0.5);
    final shown = [rect.left, rect.top, rect.width, rect.height];
    visual = core.addVisual(name: 'Colour switch', code: _visual, rect: shown);
    if (!core.pinEmbed(id: visual, shown: shown, width: 320)) throw StateError('the visual was not pinned');
  }
  core.clearSelection();
  return (images: images, pdfs: pdfs, website: website, visual: visual);
}

void _place(int id, ui.Rect rect) {
  if (!core.resizePinnedEmbed(id: id, rect: [rect.left, rect.top, rect.width, rect.height], commit: true)) {
    throw StateError('image $id was not placed');
  }
}

Future<Uint8List> _picture(int index) async {
  const width = 1200.0, height = 900.0;
  final random = math.Random(heavySeed + index);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)
    ..drawRect(
      const ui.Rect.fromLTWH(0, 0, width, height),
      ui.Paint()
        ..shader = ui.Gradient.linear(ui.Offset.zero, const ui.Offset(width, height),
            [ui.Color(0xFF000000 | random.nextInt(1 << 24)), ui.Color(0xFF000000 | random.nextInt(1 << 24))]),
    );
  for (var i = 0; i < 160; i++) {
    canvas.drawCircle(
      ui.Offset(random.nextDouble() * width, random.nextDouble() * height),
      8 + random.nextDouble() * 70,
      ui.Paint()..color = ui.Color(0x90000000 | random.nextInt(1 << 24)),
    );
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(width.toInt(), height.toInt());
  picture.dispose();
  final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  return bytes.buffer.asUint8List();
}

Uint8List heavyPdfBytes(int pages, {int? chapter}) {
  final out = BytesBuilder();
  final offsets = <int>[];
  void write(String text) => out.add(latin1.encode(text));
  void object(String body) {
    offsets.add(out.length);
    write('${offsets.length} 0 obj\n$body\nendobj\n');
  }

  write('%PDF-1.4\n');
  final outline = 4 + pages * 2;
  final contents = chapter == null ? '' : '/Outlines $outline 0 R';
  final link = chapter == null ? '' : '/Annots [<< /Subtype /Link /Rect [40 700 555 800] /Dest [${4 + chapter * 2} 0 R /Fit] >>]';
  object('<< /Type /Catalog /Pages 2 0 R $contents>>');
  object('<< /Type /Pages /Count $pages /Kids [${[for (var i = 0; i < pages; i++) '${4 + i * 2} 0 R'].join(' ')}] >>');
  object('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
  for (var page = 0; page < pages; page++) {
    object('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 3 0 R >> >> '
        '/Contents ${5 + page * 2} 0 R $link>>');
    final random = math.Random(heavySeed + page);
    final text = StringBuffer('0.9 0.93 1 rg 40 700 515 100 re f 0 0 0 rg BT /F1 28 Tf 50 745 Td (Page ${page + 1}) Tj ET\n');
    for (var line = 0; line < 44; line++) {
      final words = [for (var i = 0; i < 12; i++) String.fromCharCodes(List.generate(3 + random.nextInt(6), (_) => 97 + random.nextInt(26)))];
      text.write('BT /F1 11 Tf 50 ${675 - line * 14} Td (${words.join(' ')}) Tj ET\n');
    }
    object('<< /Length ${text.length} >>\nstream\n${text}endstream');
  }
  if (chapter != null) {
    object('<< /Type /Outlines /First ${outline + 1} 0 R /Last ${outline + 1} 0 R /Count 1 >>');
    object('<< /Title (Chapter) /Parent $outline 0 R /Dest [${4 + chapter * 2} 0 R /Fit] >>');
  }
  final start = out.length;
  write('xref\n0 ${offsets.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    write('${'$offset'.padLeft(10, '0')} 00000 n \n');
  }
  write('trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R >>\nstartxref\n$start\n%%EOF\n');
  return out.takeBytes();
}
