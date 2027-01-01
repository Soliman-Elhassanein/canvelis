import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import '../canvas/render/map_ink.dart';
import '../canvas/render/mind_map.dart';
import '../canvas/render/pinned_card.dart';
import '../src/rust/api.dart'
    show
        BranchSide,
        EmbedFrame,
        MapContentData,
        MapEditIn,
        MapEditKind,
        MapInkData,
        MapItemOut,
        MapLayout,
        MapPhotoData,
        MapTextData,
        MapTopicOut,
        MindMapOut;

extension on Rect {
  (double, double, double, double) get box => (left, top, width, height);
}

Rect itemBounds(MapItemOut item) {
  final data = item.content;
  final box = data.photo?.rect ?? data.text?.rect;
  if (box != null) return mapRect(box);
  final points = data.ink!.points;
  Rect? bounds;
  for (var i = 0; i < points.length; i += 3) {
    final dot = Rect.fromCircle(center: Offset(points[i], points[i + 1]), radius: points[i + 2] / 2);
    bounds = bounds?.expandToInclude(dot) ?? dot;
  }
  return bounds ?? Rect.zero;
}

double mapTextHeight(String text, double width, {bool heading = false}) {
  final block = mapTextBlock(text.isEmpty ? ' ' : text, width, heading: heading);
  final height = block.painter.height.ceilToDouble();
  block.painter.dispose();
  return height;
}

class MapTopic {
  MapTopic(this.frame, this.map, this.topic);

  final EmbedFrame frame;
  final MindMapOut map;
  final MapTopicOut topic;
  int get id => topic.id;
  bool get root => id == map.root;
  Rect get rect => mapRect(topic.rect);
  double get scale => frame.pictureRect.width / frame.pageWidth;
  Offset get origin => frame.pictureRect.topLeft + (rect.topLeft - mapRect(map.bounds).topLeft) * scale;
  Rect get screen => origin & (rect.size * scale);
  Offset local(Offset at) => (at - origin) / scale;
  MapTopicOut? parentOf(int child) => map.topics.where((t) => t.children.contains(child)).firstOrNull;

  static const ringGap = 5.0;

  late final MapLook look = mapLooks(map)[id]!;
  Rect get heading => mapHeadingBox(topic);

  bool blank(Offset at) {
    final text = heading;
    final edge = 9 / scale;
    return Rect.fromLTRB(edge, edge, rect.width - edge, rect.height - edge).contains(at) &&
        (at.dy < text.top - 20 || at.dy > text.bottom + 20);
  }

  bool get _growsDown => map.layout == MapLayout.vertical;
  bool get _growsLeft {
    if (root) return false;
    return rect.center.dx < mapRect(parentOf(id)!.rect).center.dx;
  }

  Offset get growAt {
    final box = screen;
    const out = ringGap;
    return _growsDown
        ? box.bottomCenter.translate(0, out)
        : _growsLeft
        ? box.centerLeft.translate(-out, 0)
        : box.centerRight.translate(out, 0);
  }

  Offset get foldAt {
    final box = screen;
    final lift = math.min(box.top, box.center.dy - 30);
    final x = _growsLeft ? box.left + 4 : box.right - 4;
    return Offset(x, _growsDown ? box.top : lift);
  }

  Size get childSize => root ? const Size(158, 56) : const Size(129, 46);

  List<MapTopicOut> get branch {
    final found = [topic];
    for (var i = 0; i < found.length; i++) {
      found.addAll(map.topics.where((other) => found[i].children.contains(other.id)));
    }
    return found;
  }

  MapItemOut? itemAt(Offset at) {
    for (final item in topic.items.reversed) {
      final ink = item.content.ink;
      if (ink == null) {
        if (itemBounds(item).contains(at)) return item;
        continue;
      }
      final mark = mapInkShapes(ink, Offset.zero);
      if (mark.fill case final fill?) {
        if ((Path()..addPolygon(fill.line, true)).contains(at)) return item;
      }
      for (final shape in mark.strokes) {
        if (shape.box case final dot?) {
          if (dot.contains(at)) return item;
        } else if (shape.stroke == 0) {
          if ((Path()..addPolygon(shape.line, true)).contains(at)) return item;
        } else {
          final radius = shape.stroke / 2;
          for (var i = 1; i < shape.line.length; i++) {
            final start = shape.line[i - 1];
            final segment = shape.line[i] - start;
            final point = at - start;
            final dot = point.dx * segment.dx + point.dy * segment.dy;
            final t = segment == Offset.zero ? 0.0 : (dot / segment.distanceSquared).clamp(0.0, 1.0);
            if ((point - segment * t).distanceSquared <= radius * radius) return item;
          }
        }
      }
    }
    return null;
  }

  int adjacent(Offset direction) {
    var nearest = double.infinity;
    var choice = id;
    for (final other in map.topics) {
      final delta = mapRect(other.rect).center - rect.center;
      final along = delta.dx * direction.dx + delta.dy * direction.dy;
      if (along <= 0) continue;
      final distance = delta.distanceSquared / along;
      if (distance < nearest) {
        choice = other.id;
        nearest = distance;
      }
    }
    return choice;
  }

  MapEditIn insert({required bool sibling}) {
    final parent = sibling ? parentOf(id) : null;
    final side = parent != null || !root ? topic.side : _lighterSide;
    return MapEditIn(
      kind: MapEditKind.insert,
      parent: parent?.id ?? id,
      index: parent == null ? topic.childCount : parent.children.indexOf(id) + 1,
      side: side,
    );
  }

  BranchSide get _lighterSide {
    final primaries = map.topics.where((other) => topic.children.contains(other.id));
    final left = primaries.where((other) => other.side == BranchSide.left).length;
    return left * 2 < primaries.length ? BranchSide.left : BranchSide.right;
  }

  MapEditIn? sprout(Offset release) {
    if (screen.inflate(24).contains(release)) return null;
    final center = rect.topLeft + local(release);
    final size = childSize;
    return MapEditIn(
      kind: MapEditKind.insert,
      parent: id,
      index: topic.childCount,
      side: !root
          ? topic.side
          : center.dx < rect.center.dx
          ? BranchSide.left
          : BranchSide.right,
      at: (center.dx - size.width / 2, center.dy - size.height / 2),
    );
  }

  MapEditIn? drop(Offset delta, Offset release) {
    if (root) return null;
    final at = rect.topLeft + local(release);
    final old = parentOf(id)!;
    for (final target in map.topics) {
      if (target.id == id || !mapRect(target.rect).contains(at)) continue;
      for (MapTopicOut? p = target; p != null; p = parentOf(p.id)) {
        if (p.id == id) return null;
      }
      return MapEditIn(
        kind: MapEditKind.reparent,
        topic: id,
        parent: target.id,
        index: target.childCount - (target.id == old.id ? 1 : 0),
        side: target.id == map.root ? topic.side : target.side,
      );
    }
    final vertical = map.layout == MapLayout.vertical;
    final peers = old.children.where((child) => child != id).toList();
    for (final sibling in map.topics) {
      final index = peers.indexOf(sibling.id);
      if (index < 0) continue;
      final box = mapRect(sibling.rect);
      final axis = vertical ? at.dx : at.dy;
      final start = vertical ? box.left : box.top;
      final end = vertical ? box.right : box.bottom;
      if (vertical ? at.dy < box.top || at.dy > box.bottom : at.dx < box.left || at.dx > box.right) continue;
      if ((axis - start).abs() > 16 && (axis - end).abs() > 16) continue;
      return MapEditIn(
        kind: MapEditKind.reparent,
        topic: id,
        parent: old.id,
        index: index + (axis >= end ? 1 : 0),
        side: sibling.side,
      );
    }
    final next = rect.topLeft + delta;
    return MapEditIn(kind: MapEditKind.place, topic: id, at: (next.dx, next.dy));
  }

  MapEditIn resize(Offset delta) {
    var width = math.max(topic.headingAt.$1 + 36, rect.width + delta.dx);
    var height = math.max(40.0, rect.height + delta.dy);
    for (final item in topic.items) {
      final box = itemBounds(item);
      width = math.max(width, box.right);
      height = math.max(height, box.bottom);
    }
    final (left, top) = topic.centered ? (0.0, 0.0) : topic.headingAt;
    height = math.max(height, top + mapTextHeight(topic.heading, width - left, heading: true));
    return MapEditIn(kind: MapEditKind.resize, topic: id, size: (width, height));
  }

  List<MapEditIn> grow(Rect area, MapEditIn change) => [
    if (area.bottom > rect.height || area.right > rect.width)
      MapEditIn(
        kind: MapEditKind.resize,
        topic: id,
        size: (math.max(rect.width, area.right), math.max(rect.height, area.bottom)),
      ),
    change,
  ];

  List<MapEditIn> write(String value, {MapItemOut? item, Offset? noteAt}) {
    if (item == null && noteAt == null) {
      final edit = MapEditIn(kind: MapEditKind.heading, topic: id, text: value);
      return topic.centered ? [edit] : grow(mapHeadingBox(topic, value), edit);
    }
    if (value.isEmpty && item != null) return [MapEditIn(kind: MapEditKind.remove, topic: id, item: item.id)];
    final box = item != null ? itemBounds(item) : noteAt! & Size(math.max(80.0, rect.width - noteAt.dx - 8), 32);
    final area = box.topLeft & Size(box.width, mapTextHeight(value, box.width));
    return grow(
      area,
      MapEditIn(
        kind: item == null ? MapEditKind.add : MapEditKind.replace,
        topic: id,
        item: item?.id,
        content: MapContentData(
          text: MapTextData(text: value, rect: area.box),
        ),
      ),
    );
  }

  List<MapEditIn> addPhoto(Offset start, Size size) {
    final area = start & size;
    return grow(
      area,
      MapEditIn(
        kind: MapEditKind.add,
        topic: id,
        content: MapContentData(photo: MapPhotoData(assetId: 0, rect: area.box)),
      ),
    );
  }

  List<MapEditIn> move(MapItemOut? item, Offset delta) {
    final before = item == null ? heading : itemBounds(item);
    final offset = Offset(math.max(-before.left, delta.dx), math.max(-before.top, delta.dy));
    final after = before.shift(offset);
    if (item == null) {
      return grow(after, MapEditIn(kind: MapEditKind.moveHeading, topic: id, at: (after.left, after.top)));
    }
    final data = item.content;
    final MapContentData content;
    if (data.text case final text?) {
      content = MapContentData(
        text: MapTextData(text: text.text, rect: after.box),
      );
    } else if (data.photo case final photo?) {
      content = MapContentData(
        photo: MapPhotoData(assetId: photo.assetId, rect: after.box),
      );
    } else {
      final ink = data.ink!;
      final points = Float32List.fromList(ink.points);
      for (var i = 0; i < points.length; i += 3) {
        points[i] += offset.dx;
        points[i + 1] += offset.dy;
      }
      content = MapContentData(
        ink: MapInkData(
          color: ink.color,
          highlighter: ink.highlighter,
          fillOpacity: ink.fillOpacity,
          dash: ink.dash,
          points: points,
        ),
      );
    }
    return grow(after, MapEditIn(kind: MapEditKind.replace, topic: id, item: item.id, content: content));
  }
}
