import 'dart:typed_data';
import 'dart:ui';

import 'package:canvelis/embeds/map_topic.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:flutter_test/flutter_test.dart';

MapTopicOut node(int id, double x, double y, {List<int> children = const [], List<MapItemOut> items = const []}) =>
    MapTopicOut(
      id: id,
      heading: 'topic',
      headingAt: (12, 12),
      rect: (x, y, 200, 120),
      side: BranchSide.right,
      collapsed: false,
      childCount: children.length,
      children: Uint32List.fromList(children),
      items: items,
    );

void main() {
  final frame = EmbedFrame(
    id: 9,
    assetId: 0,
    textStamp: 0,
    name: 'Heart',
    kind: EmbedKind.mindMap,
    pageWidth: 712,
    rect: Float64List.fromList([15, 35, 356, 204]),
    fullLength: false,
    damaged: false,
    selected: false,
    seeThrough: true,
  );
  final ink = MapItemOut(
    id: 6,
    content: MapContentData(
      ink: MapInkData(
        color: 0xff334455,
        highlighter: false,
        fillOpacity: 0,
        points: Float32List.fromList([10, 12, 2, 20, 28, 4]),
      ),
    ),
  );
  final map = MindMapOut(
    root: 1,
    layout: MapLayout.twoSided,
    bounds: (0, -144, 712, 408),
    topics: [
      node(1, 0, 0, children: [2, 3, 4]),
      node(2, 256, -144, children: [5], items: [ink]),
      node(3, 256, 0),
      node(4, 256, 144),
      node(5, 512, -144),
    ],
  );
  final target = MapTopic(frame, map, map.topics[1]);

  test('Negative bounds and zoom map to topic coordinates once', () {
    expect(target.origin, const Offset(143, 35));
    expect(target.local(const Offset(148, 41)), const Offset(10, 12));
    expect(target.adjacent(const Offset(0, 1)), 3);
    expect(target.adjacent(const Offset(1, 0)), 5);
  });

  test('Open space preserves root coordinates and a descendant cannot become a parent', () {
    final place = target.drop(const Offset(-140, -185), const Offset(172, -27))!;
    expect(place.kind, MapEditKind.place);
    expect(place.at, (116.0, -329.0));
    expect(target.drop(const Offset(256, 0), const Offset(300, 50)), isNull);
  });

  test('Between siblings uses the index after removal, on a topic uses its child list', () {
    final order = target.drop(const Offset(0, 216), const Offset(190, 173))!;
    expect((order.parent, order.index), (1, 1));
    final move = target.drop(const Offset(0, 288), const Offset(190, 199))!;
    expect((move.parent, move.index), (4, 0));
  });

  test('Ink hits the visible stroke and leaves a note in the open center accessible', () {
    final stroke = MapItemOut(
      id: 2,
      content: MapContentData(
        ink: MapInkData(
          color: 0xff000000,
          highlighter: false,
          fillOpacity: 0,
          points: Float32List.fromList([10, 40, 4, 10, 110, 4, 110, 110, 4]),
        ),
      ),
    );
    const note = MapItemOut(
      id: 1,
      content: MapContentData(text: MapTextData(text: 'Note', rect: (40, 60, 40, 30))),
    );
    final mixed = MapTopic(frame, map, node(2, 256, -144, items: [note, stroke]));
    expect(mixed.itemAt(const Offset(60, 75)), same(note));
    expect(mixed.itemAt(const Offset(90, 95)), isNull);
    expect(mixed.itemAt(const Offset(10, 52)), same(stroke));
  });

  test('Moving ink keeps identity and widths without modifying displayed samples', () {
    final change = target.move(ink, const Offset(20, 14)).single;
    expect(change.item, 6);
    expect(change.content!.ink!.points, [30, 26, 2, 40, 42, 4]);
    expect(ink.content.ink!.points, [10, 12, 2, 20, 28, 4]);
  });

  test('Photo intake grows the topic and remains unregistered until commit', () {
    final edits = target.addPhoto(const Offset(150, 94), const Size(144, 108));
    expect(edits.first.size, (294.0, 202.0));
    expect(edits.last.content!.photo!.assetId, 0);
  });
}
