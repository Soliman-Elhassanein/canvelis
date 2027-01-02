import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart' show StringCharacters;

import '../canvas/render/mind_map.dart';
import '../canvas/render/text_box.dart';
import '../canvas/render/recorder_rest.dart';
import '../canvas/render/text_marks.dart';
import '../canvas/render/typed_page_layout.dart';
import '../settings.dart' show HighlighterOverlap;
import '../src/rust/api.dart' as core;
import '../src/rust/export.dart';

const _fontFiles = ['InstrumentSans-Regular', 'InstrumentSans-Bold', 'IBMPlexSansArabic-Regular', 'IBMPlexSansArabic-Bold',
  'IBMPlexMono-Regular'];
const _firstPicture = 0x40000000;
const _pictureSharpness = 4;
const _mostPictureSide = 4096.0;
const _slant = 0.25;

class TextWordOut {
  TextWordOut(this.text, this.place, this.baseline, this.size, this.color,
      {required this.fonts, required this.slanted, required this.fromRight});

  final String text;
  final Rect place;
  final double baseline;
  final double size;
  final Color color;
  final List<int> fonts;
  final bool slanted;
  final bool fromRight;
  ShapedWord shaped = const ShapedWord(glyphs: [], width: 0);
  ({int id, Rect place})? picture;

  double get stretch => shaped.width > 0 ? place.width / shaped.width : size;
  double get slant => slanted ? _slant : 0;

  Map<int, String> get letters {
    final starts = {for (final glyph in shaped.glyphs) glyph.letter}.toList()..sort();
    return {
      for (final (index, start) in starts.indexed)
        start: text.substring(start, index + 1 < starts.length ? starts[index + 1] : text.length),
    };
  }
}

typedef TextBoxOut = ({String plain, List<TextShape> shapes, List<TextWordOut> words, List<({int assetId, Rect place})> images});
typedef TextBoxKey = ({int stamp, double width, String text, bool page, ({bool heading, double size, Color ink, bool centered})? label, BigInt? samples});

typedef MapHeadingKey = (String, double, bool, (double, double), Size, bool);

MapHeadingKey _headingKey(core.MapTopicOut topic) =>
    (topic.heading, topic.headingSize, topic.centered, topic.headingAt, mapRect(topic.rect).size, topic.items.isEmpty);

class ExportTexts {
  const ExportTexts({this.boxes = const {}, this.fonts = const [], this.pictures = const [], this.headings = const {}});

  final Map<TextBoxKey, TextBoxOut> boxes;
  final List<FontPart> fonts;
  final List<ExportImage> pictures;
  final Map<MapHeadingKey, Rect> headings;

  static TextBoxKey _keyOf(ExportEmbed embed) => embed.sound != null
      ? (stamp: 0, width: embed.pageWidth, text: embed.sound!.$1, page: false, samples: embed.sound!.$2, label: null)
      : embed.page != null
      ? (stamp: embed.page!.stamp, width: embed.pageWidth, text: embed.page!.text, page: true, samples: null, label: null)
      : (stamp: embed.text!.stamp, width: embed.pageWidth, text: embed.text!.text, page: false, samples: null, label: null);

  TextBoxOut? of(ExportEmbed embed) => boxes[_keyOf(embed)];

  static TextBoxKey _label(MapLabel label) => (stamp: 0, width: label.clip.width, text: label.text,
      page: false, samples: null, label: (heading: label.heading, size: label.size, ink: label.ink, centered: label.centered));

  void drawMap(core.MindMapOut map, Rect rect, Rect visible,
      void Function(TextBoxOut, Offset, double, Rect, ui.BlendMode) draw, {HighlighterOverlap overlap = HighlighterOverlap.blend}) {
    final scale = rect.width / map.bounds.$3;
    if (!scale.isFinite || scale <= 0) return;
    final area = (visible.topLeft - rect.topLeft) / scale & (visible.size / scale);
    Rect headingBox(core.MapTopicOut topic) => headings[_headingKey(topic)] ?? mapHeadingBox(topic);
    for (final layer in mapLayers(map, visible: area, overlap: overlap, headingBox: headingBox)) {
      final target = (rect.topLeft + layer.clip.topLeft * scale) & (layer.clip.size * scale);
      final clip = target.intersect(visible);
      if (clip.isEmpty) continue;
      switch (layer) {
        case MapLabel():
          if (boxes[_label(layer)] case final box?) draw(box, target.topLeft, scale, clip, ui.BlendMode.srcOver);
        case MapPicture():
          draw((plain: '', shapes: const [], words: const [], images: [(assetId: layer.assetId, place: layer.clip)]),
              rect.topLeft, scale, clip, ui.BlendMode.srcOver);
        case MapShapes():
          draw((plain: '', shapes: layer.shapes.toList(), words: const [], images: const []),
              rect.topLeft, scale, clip, layer.blend);
      }
    }
  }
}

typedef PathStep = (String step, List<Offset> to);

List<PathStep> pathOf(TextShape shape) {
  final box = shape.box;
  if (box == null) {
    return [for (final (index, point) in shape.line.indexed) (index == 0 ? 'M' : 'L', [point])];
  }
  const round = 0.5522847498;
  Offset at(double x, double y) => Offset(x, y);
  List<Offset> turn(Offset from, Offset corner, Offset to) =>
      [Offset.lerp(from, corner, round)!, Offset.lerp(to, corner, round)!, to];
  final Rect(:left, :top, :right, :bottom) = box.outerRect;
  final (tl, tr, br, bl) = (box.tlRadiusX, box.trRadiusX, box.brRadiusX, box.blRadiusX);
  return [
    ('M', [at(left + tl, top)]),
    ('L', [at(right - tr, top)]),
    if (tr > 0) ('C', turn(at(right - tr, top), at(right, top), at(right, top + tr))),
    ('L', [at(right, bottom - br)]),
    if (br > 0) ('C', turn(at(right, bottom - br), at(right, bottom), at(right - br, bottom))),
    ('L', [at(left + bl, bottom)]),
    if (bl > 0) ('C', turn(at(left + bl, bottom), at(left, bottom), at(left, bottom - bl))),
    ('L', [at(left, top + tl)]),
    if (tl > 0) ('C', turn(at(left, top + tl), at(left, top), at(left + tl, top))),
    ('Z', const []),
  ];
}

String fine(double value) {
  if (!value.isFinite) return '0';
  final text = value.toStringAsFixed(6).replaceFirst(RegExp(r'\.?0+$'), '');
  return text == '-0' ? '0' : text;
}

Future<ExportTexts> exportTexts(ExportGeometry geometry, {required bool outlines}) async {
  final embeds = <TextBoxKey, ({ExportEmbed embed, double scale})>{};
  final headings = <MapHeadingKey, Rect>{};
  Rect measure(core.MapTopicOut topic) => headings.putIfAbsent(_headingKey(topic), () => mapHeadingBox(topic));
  for (final embed in geometry.pages.expand((page) => page.embeds)) {
    final scale = (embed.right - embed.left) / embed.pageWidth;
    void keep(TextBoxKey key) {
      if (!embeds.containsKey(key) || embeds[key]!.scale < scale) embeds[key] = (embed: embed, scale: scale);
    }
    if (embed.mindMap case final map?) {
      for (final label in mapLayers(map, headingBox: measure).whereType<MapLabel>()) {
        keep(ExportTexts._label(label));
      }
    } else if (embed.text != null || embed.page != null || embed.sound != null) {
      keep(ExportTexts._keyOf(embed));
    }
  }
  if (embeds.isEmpty) return ExportTexts(headings: headings);
  final imgById = {for (final image in geometry.images) image.assetId: image};
  final watch = Stopwatch()..start();
  final labels = <TextBlock>[];
  final layouts = <TextBoxLayout>[];
  final pageLayouts = <TypedPageLayout>[];
  final boxes = <TextBoxKey, TextBoxOut>{};
  final drawn = <TextWordOut, ({TextBlock block, Offset origin})>{};
  try {
    for (final MapEntry(:key, value: (:embed, scale: _)) in embeds.entries) {
      if (watch.elapsedMilliseconds > 8) {
        await Future<void>.delayed(Duration.zero);
        watch.reset();
      }
      if (key.label case (:final heading, :final size, :final ink, :final centered)) {
        final block = mapTextBlock(key.text, key.width, heading: heading, size: size, ink: ink, centered: centered);
        labels.add(block);
        final words = _wordsOf(block).toList();
        for (final word in words) {
          drawn[word] = (block: block, origin: Offset.zero);
        }
        boxes[key] = (plain: key.text, shapes: const [], words: words, images: const []);
        continue;
      }
      if (embed.page case final page?) {
        final layout = TypedPageLayout.light(
          page,
          embed.pageWidth,
          imageInfo: (id) => imgById[id] == null ? null : (imgById[id]!.widthPx, imgById[id]!.heightPx),
        );
        pageLayouts.add(layout);
        final words = <TextWordOut>[];
        for (final slice in layout.slices) {
          for (final word in _wordsOf(slice.block, origin: slice.origin, firstLine: slice.firstLine, lastLine: slice.lastLine)) {
            words.add(word);
            drawn[word] = (block: slice.block, origin: slice.origin);
          }
        }
        final shapes = <TextShape>[...layout.backgroundShapes(), ...layout.shapes];
        final pageImages = <({int assetId, Rect place})>[];
        for (final image in layout.images) {
          final id = image.assetId;
          if (!image.missing && id != null && imgById.containsKey(id)) {
            pageImages.add((assetId: id, place: image.rect));
          } else {
            shapes.add((box: RRect.fromRectAndRadius(image.rect, const Radius.circular(8)), line: const [], color: layout.paper, stroke: 0));
            shapes.add((box: RRect.fromRectAndRadius(image.rect, const Radius.circular(8)), line: const [], color: layout.lineColor, stroke: 1.5));
          }
        }
        boxes[key] = (plain: layout.plain, shapes: shapes, words: words, images: pageImages);
        continue;
      }
      final layout = embed.sound == null ? TextBoxLayout.fromEmbed(embed.text!, embed.pageWidth) : recorderRest(embed.sound!);
      layouts.add(layout);
      final words = <TextWordOut>[];
      for (final block in layout.blocks) {
        for (final word in _wordsOf(block)) {
          words.add(word);
          drawn[word] = (block: block, origin: block.at);
        }
      }
      boxes[key] = (plain: layout.plain, shapes: layout.shapes, words: words, images: const []);
    }
    final words = [for (final box in boxes.values) ...box.words];
    final fonts = [for (final name in _fontFiles) Uint8List.sublistView(await rootBundle.load('assets/fonts/$name.ttf'))];
    final shaped = await core.shapeText(
      fonts: fonts,
      words: [
        for (final word in words) TextWord(text: word.text, fonts: Uint32List.fromList(word.fonts), rightToLeft: word.fromRight),
        TextWord(text: ' ', fonts: Uint32List.fromList(const [0]), rightToLeft: false),
      ],
      outlines: outlines,
    );
    if (shaped == null) throw StateError('A bundled font could not be read');
    final pictures = <ExportImage>[];
    final glyphs = shaped.words.iterator;
    for (final MapEntry(:key, value: box) in boxes.entries) {
      final scale = embeds[key]!.scale / geometry.unitPerPx;
      for (final word in box.words) {
        word.shaped = (glyphs..moveNext()).current;
        if (word.shaped.glyphs.isNotEmpty || word.text == ' ') continue;
        final Rect(:left, :top, :right, :bottom) = word.place;
        final area = Rect.fromLTRB(left, top - word.size * 0.25, right, bottom + word.size * 0.25);
        final ratio = math.min(scale * _pictureSharpness, _mostPictureSide / area.longestSide);
        final entry = drawn[word]!;
        final (bytes, width, height) = await _picture(entry.block, entry.origin, area, ratio);
        final id = _firstPicture + pictures.length;
        pictures.add(ExportImage(assetId: id, jpeg: false, widthPx: width, heightPx: height, bytes: bytes));
        word.picture = (id: id, place: Rect.fromLTWH(area.left, area.top, width / ratio, height / ratio));
      }
    }
    return ExportTexts(boxes: boxes, fonts: shaped.fonts, pictures: pictures, headings: headings);
  } finally {
    for (final label in labels) {
      label.painter.dispose();
    }
    for (final layout in layouts) {
      layout.dispose();
    }
    for (final layout in pageLayouts) {
      layout.dispose();
    }
  }
}

List<int> _fontsOf(int marks) => marks & codeText != 0 ? const [4, 0, 2] : marks & boldText != 0 ? const [1, 3] : const [0, 2];

final _tokens = RegExp(r'\s+|\S+');

Iterable<TextWordOut> _wordsOf(TextBlock block, {Offset? origin, int? firstLine, int? lastLine}) sync* {
  final atOrigin = origin ?? block.at;
  final lines = TextLines(block.painter);
  if (lines.metrics.isEmpty) return;
  List<TextBox> boxesOf(int start, int end) =>
      block.painter.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end));
  int lineOf(TextBox box) => lines.indexAt((box.top + box.bottom) / 2);
  for (final (:start, :end, :marks) in block.parts) {
    for (final match in _tokens.allMatches(block.text.substring(start, end))) {
      final (from, to) = (start + match.start, start + match.end);
      final blank = match[0]!.trim().isEmpty;
      final pieces = <({int start, int end, int line, TextDirection direction, Rect place})>[];
      void add(int start, int end, List<TextBox> boxes) => pieces.add((start: start, end: end, line: lineOf(boxes.first),
          direction: boxes.first.direction, place: boxes.map((box) => box.toRect()).reduce((a, b) => a.expandToInclude(b))));
      final boxes = boxesOf(from, blank ? from + 1 : to);
      if (boxes.isEmpty) continue;
      if (boxes.every((box) => lineOf(box) == lineOf(boxes.first) && box.direction == boxes.first.direction)) {
        add(from, blank ? from + 1 : to, boxes);
      } else {
        var at = from;
        for (final letter in match[0]!.characters) {
          final next = at + letter.length;
          final own = boxesOf(at, next);
          final last = pieces.lastOrNull;
          if (own.isEmpty || last != null && last.line == lineOf(own.first) && last.direction == own.first.direction) {
            if (last != null) {
              pieces.last = (start: last.start, end: next, line: last.line, direction: last.direction,
                  place: own.fold(last.place, (place, box) => place.expandToInclude(box.toRect())));
            }
          } else {
            add(at, next, own);
          }
          at = next;
        }
      }
      for (final (:start, :end, :line, :direction, :place) in pieces) {
        if (place.width <= 0) continue;
        if (firstLine != null && line < firstLine || lastLine != null && line > lastLine) continue;
        final style = block.style(marks);
        yield TextWordOut(blank ? ' ' : block.text.substring(start, end), place.shift(atOrigin),
            atOrigin.dy + lines.metrics[line].baseline, style.fontSize!, style.color!,
            fonts: _fontsOf(marks), slanted: style.fontStyle == FontStyle.italic, fromRight: direction == TextDirection.rtl);
      }
    }
  }
}

Future<(Uint8List, int, int)> _picture(TextBlock block, Offset origin, Rect area, double ratio) async {
  final (width, height) = ((area.width * ratio).ceil(), (area.height * ratio).ceil());
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)
    ..scale(ratio)
    ..translate(-area.left, -area.top);
  block.painter.paint(canvas, origin);
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(width, height);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) throw StateError('PNG encoding gave no bytes');
      return (Uint8List.sublistView(bytes), width, height);
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}
