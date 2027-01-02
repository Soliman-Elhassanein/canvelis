import 'dart:math' as math;
import 'dart:ui' show Image;

import 'package:flutter/painting.dart';

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show MapPhotoData, MapTopicOut, MindMapOut;
import '../../theme/brand.dart' show BrandTokens, darkTextColor, mapBranchColors, mapRootFill, mapRootTint, mapShadow;
import 'map_ink.dart';
import 'text_box.dart';
import 'text_marks.dart' show boldText, startsFromRight;

final mapHeadingStyle = textBoxStyle(darkTextColor, 20, marks: boldText);
final mapTextStyle = textBoxStyle(darkTextColor, 16);

TextStyle mapHeadingStyleOf(MapTopicOut topic, Color ink) => textBoxStyle(ink, topic.headingSize, marks: boldText);

TextBlock mapTextBlock(
  String text,
  double width, {
  required bool heading,
  double size = 20,
  Color ink = darkTextColor,
  bool centered = false,
}) {
  final style = heading ? textBoxStyle(ink, size, marks: boldText) : mapTextStyle;
  final block = TextBlock(
    text,
    [(start: 0, end: text.length, marks: heading ? boldText : 0)],
    (_) => style,
    fromRight: startsFromRight(text),
  );
  if (centered) block.painter.textAlign = TextAlign.center;
  block.painter.layout(minWidth: centered ? width : 0, maxWidth: width);
  return block;
}

Rect mapHeadingBox(MapTopicOut topic, [String? draft]) {
  final text = draft ?? topic.heading;
  final card = mapRect(topic.rect).size;
  final at = Offset(topic.headingAt.$1, topic.headingAt.$2);
  TextBlock layout(double width) =>
      mapTextBlock(text.isEmpty ? ' ' : text, width, heading: true, size: topic.headingSize, centered: topic.centered);
  if (!topic.centered) {
    final block = layout(card.width - at.dx);
    final height = block.painter.height.ceilToDouble();
    block.painter.dispose();
    return at & Size(card.width - at.dx, height);
  }
  final limit = topic.headingSize >= 23 ? 300.0 : topic.headingSize >= 18 ? 250.0 : 220.0;
  final room = card.width - at.dx * 2;
  final block = layout(room);
  final width = draft == null ? room : math.max(room, math.min(block.painter.maxIntrinsicWidth.ceilToDouble(), limit));
  block.painter.layout(minWidth: width, maxWidth: width);
  final height = block.painter.height.ceilToDouble();
  block.painter.dispose();
  final top = topic.items.isEmpty ? math.max(0.0, (card.height - height) / 2) : at.dy;
  return Rect.fromLTWH((card.width - width) / 2, top, width, height);
}

typedef MapLook = ({int depth, Color line, Color fill, Color ink, double radius, double stroke});

MapLook _look(int depth, ({Color line, Color fill}) branch, {required bool bare}) {
  final bold = depth == 0 && bare;
  return (
    depth: depth,
    line: depth == 0 ? mapRootFill : branch.line,
    fill: depth == 0 ? (bold ? mapRootFill : mapRootTint) : depth == 1 ? branch.fill : BrandTokens.light.sheetPlain,
    ink: bold ? BrandTokens.light.sheetPlain : darkTextColor,
    radius: const [20.0, 17.0, 14.0][math.min(depth, 2)],
    stroke: 1.5,
  );
}

MapLook mapTopicLook({required int depth, required int primary, required bool bare}) =>
    _look(depth, mapBranchColors[primary % mapBranchColors.length], bare: bare);

Map<int, MapLook> mapLooks(MindMapOut map) {
  final topics = {for (final topic in map.topics) topic.id: topic};
  final looks = <int, MapLook>{};
  void visit(int id, int depth, ({Color line, Color fill}) branch) {
    final topic = topics[id];
    if (topic == null || looks.containsKey(id)) return;
    looks[id] = _look(depth, branch, bare: topic.items.isEmpty);
    for (final (index, child) in topic.children.indexed) {
      visit(child, depth + 1, depth == 0 ? mapBranchColors[index % mapBranchColors.length] : branch);
    }
  }

  visit(map.root, 0, mapBranchColors.first);
  for (final topic in map.topics) {
    visit(topic.id, 1, mapBranchColors.first);
  }
  return looks;
}

List<Offset> mapCurve(Offset from, Offset to, {required bool vertical}) {
  if (vertical ? from.dx == to.dx : from.dy == to.dy) return [from, to];
  final middle = (from + to) / 2;
  final first = vertical ? Offset(from.dx, middle.dy) : Offset(middle.dx, from.dy);
  final second = vertical ? Offset(to.dx, middle.dy) : Offset(middle.dx, to.dy);
  const steps = 32;
  return [
    for (var i = 0; i <= steps; i++)
      if (i / steps case final t)
        from * ((1 - t) * (1 - t) * (1 - t)) +
            first * (3 * (1 - t) * (1 - t) * t) +
            second * (3 * (1 - t) * t * t) +
            to * (t * t * t),
  ];
}

Rect mapRect((double, double, double, double) box) => Rect.fromLTWH(box.$1, box.$2, box.$3, box.$4);

Iterable<MapPhotoData> mapPhotos(MindMapOut map) sync* {
  for (final topic in map.topics) {
    for (final item in topic.items) {
      if (item.content.photo case final photo?) yield photo;
    }
  }
}

sealed class MapLayer {
  const MapLayer(this.clip);
  final Rect clip;
}

class MapShapes extends MapLayer {
  const MapShapes(super.clip, this.shapes, {this.blend = BlendMode.srcOver});
  final BlendMode blend;
  final Iterable<TextShape> shapes;
}

class MapLabel extends MapLayer {
  const MapLabel(
    super.clip,
    this.text, {
    required this.heading,
    this.size = 20,
    this.ink = darkTextColor,
    this.centered = false,
  });
  final String text;
  final bool heading;
  final double size;
  final Color ink;
  final bool centered;

  TextBlock block() => mapTextBlock(text, clip.width, heading: heading, size: size, ink: ink, centered: centered);
}

class MapPicture extends MapLayer {
  const MapPicture(super.clip, this.assetId);
  final int assetId;
}

Iterable<MapLayer> mapLayers(
  MindMapOut map, {
  Rect? visible,
  HighlighterOverlap overlap = HighlighterOverlap.blend,
  Map<int, MapLook>? shownAs,
  Rect Function(MapTopicOut) headingBox = mapHeadingBox,
}) sync* {
  final bounds = mapRect(map.bounds);
  final origin = -bounds.topLeft;
  final area = Offset.zero & bounds.size;
  Offset point((double, double) xy) => origin + Offset(xy.$1, xy.$2);
  final looks = shownAs ?? mapLooks(map);
  yield MapShapes(area, [
    for (final topic in map.topics)
      if ((topic.connectorEndpoints, looks[topic.id]!) case ((final from, final to), final look))
        (
          box: null,
          line: mapCurve(point(from), point(to), vertical: _fromAbove(topic, to)),
          color: look.line,
          stroke: look.depth == 1 ? 4.0 : 3.0,
        ),
  ]);
  for (final topic in map.topics) {
    final box = mapRect(topic.rect).shift(origin);
    final around = box.inflate(_shadowReach);
    if (visible != null && !visible.overlaps(around)) continue;
    final look = looks[topic.id]!;
    final card = RRect.fromRectAndRadius(box, Radius.circular(math.min(look.radius, box.shortestSide / 2)));
    yield MapShapes(around, [
      for (var spread = look.depth == 0 ? 4.0 : 2.0; spread >= 0; spread--)
        (box: card.inflate(spread).shift(const Offset(0, 3)), line: const [], color: mapShadow, stroke: 0.0),
      (box: card, line: const [], color: look.fill, stroke: 0.0),
      (box: card.deflate(look.stroke / 2), line: const [], color: look.line, stroke: look.stroke),
    ]);
    if (visible != null && !visible.overlaps(box)) continue;
    final heading = topic.heading.isEmpty ? Rect.zero : headingBox(topic).shift(box.topLeft);
    final clip = Rect.fromLTRB(heading.left, heading.top, heading.right, box.bottom);
    if (!heading.isEmpty && !clip.isEmpty) {
      yield MapLabel(
        clip,
        topic.heading,
        heading: true,
        size: topic.headingSize,
        ink: look.ink,
        centered: topic.centered,
      );
    }
    for (final item in topic.items) {
      final content = item.content;
      if (content.photo case final photo?) {
        yield MapPicture(mapRect(photo.rect).shift(box.topLeft), photo.assetId);
      } else if (content.text case final label?) {
        yield MapLabel(mapRect(label.rect).shift(box.topLeft), label.text, heading: false);
      } else if (content.ink case final ink?) {
        final mark = mapInkShapes(ink, box.topLeft, overlap: overlap);
        if (mark.fill case final fill?) yield MapShapes(box, [fill]);
        yield MapShapes(box, mark.strokes, blend: mark.blend);
      }
    }
  }
}

const _shadowReach = 7.0;

bool _fromAbove(MapTopicOut topic, (double, double) to) {
  final offset = Offset(to.$1, to.$2) - mapRect(topic.rect).center;
  return offset.dy.abs() > offset.dx.abs();
}

void paintMindMap(
  Canvas canvas,
  Rect target,
  MindMapOut map, {
  HighlighterOverlap overlap = HighlighterOverlap.blend,
  Map<int, MapLook>? looks,
  required Image? Function(int assetId, double shownSide) image,
}) {
  final scale = target.width / map.bounds.$3;
  if (target.isEmpty || !scale.isFinite || scale <= 0) return;
  canvas
    ..save()
    ..clipRect(target)
    ..translate(target.left, target.top)
    ..scale(scale);
  try {
    final visible = canvas.getLocalClipBounds();
    for (final layer in mapLayers(map, visible: visible, overlap: overlap, shownAs: looks)) {
      if (!visible.overlaps(layer.clip)) continue;
      canvas.save();
      try {
        canvas.clipRect(layer.clip);
        switch (layer) {
          case MapShapes():
            for (final shape in layer.shapes) {
              final paint = Paint()
                ..color = shape.color
                ..blendMode = layer.blend;
              if (shape.stroke > 0) {
                paint
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = shape.stroke
                  ..strokeJoin = StrokeJoin.round
                  ..strokeCap = StrokeCap.round;
              }
              if (shape.box case final box?) {
                canvas.drawRRect(box, paint);
              } else {
                canvas.drawPath(Path()..addPolygon(shape.line, shape.stroke == 0), paint);
              }
            }
          case MapLabel():
            final block = layer.block();
            try {
              block.painter.paint(canvas, layer.clip.topLeft);
            } finally {
              block.painter.dispose();
            }
          case MapPicture():
            final photo = image(layer.assetId, layer.clip.longestSide * scale);
            if (photo == null) continue;
            final source = Rect.fromLTWH(0, 0, photo.width.toDouble(), photo.height.toDouble());
            canvas.drawImageRect(photo, source, layer.clip, Paint()..filterQuality = FilterQuality.low);
        }
      } finally {
        canvas.restore();
      }
    }
  } finally {
    canvas.restore();
  }
}
