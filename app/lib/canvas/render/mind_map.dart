import 'dart:ui';

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show MindMapOut, MapPhotoData;
import '../../theme/brand.dart' show BrandTokens, darkTextColor, documentLine, documentSubtleInk;
import 'map_ink.dart';
import 'text_box.dart';
import 'text_marks.dart' show boldText, startsFromRight;

final mapHeadingStyle = textBoxStyle(darkTextColor, 20, marks: boldText);
final mapTextStyle = textBoxStyle(darkTextColor, 16);

TextBlock mapTextBlock(String text, double width, {required bool heading}) {
  final block = TextBlock(
    text,
    [(start: 0, end: text.length, marks: heading ? boldText : 0)],
    (_) => heading ? mapHeadingStyle : mapTextStyle,
    fromRight: startsFromRight(text),
  );
  block.painter.layout(maxWidth: width);
  return block;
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
  const MapLabel(super.clip, this.text, {required this.heading});
  final String text;
  final bool heading;
}

class MapPicture extends MapLayer {
  const MapPicture(super.clip, this.assetId);
  final int assetId;
}

Iterable<MapLayer> mapLayers(MindMapOut map, {Rect? visible, HighlighterOverlap overlap = HighlighterOverlap.blend}) sync* {
  final bounds = mapRect(map.bounds);
  final origin = -bounds.topLeft;
  final area = Offset.zero & bounds.size;
  Offset point((double, double) xy) => origin + Offset(xy.$1, xy.$2);
  yield MapShapes(area, [
    for (final topic in map.topics)
      if (topic.connectorEndpoints case (final from, final to))
        (box: null, line: [point(from), point(to)], color: documentSubtleInk, stroke: 2.0),
  ]);
  for (final topic in map.topics) {
    final box = mapRect(topic.rect).shift(origin);
    if (visible != null && !visible.overlaps(box)) continue;
    final border = RRect.fromRectAndRadius(box, Radius.zero);
    yield MapShapes(box, [
      (box: border, line: const [], color: BrandTokens.light.sheetPlain, stroke: 0.0),
      (box: border.deflate(0.75), line: const [], color: documentLine, stroke: 1.5),
    ]);
    final (x, y) = topic.headingAt;
    final heading = Rect.fromLTRB(box.left + x, box.top + y, box.right, box.bottom);
    if (topic.heading.isNotEmpty && !heading.isEmpty) yield MapLabel(heading, topic.heading, heading: true);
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

void paintMindMap(
  Canvas canvas,
  Rect target,
  MindMapOut map, {
  HighlighterOverlap overlap = HighlighterOverlap.blend,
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
    for (final layer in mapLayers(map, visible: visible, overlap: overlap)) {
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
            final block = mapTextBlock(layer.text, layer.clip.width, heading: layer.heading);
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
