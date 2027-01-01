import 'dart:typed_data';
import 'dart:ui';

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/map_ink.dart';
import 'package:canvelis/canvas/render/mind_map.dart';
import 'package:canvelis/canvas/render/same_frame.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/mind_map.dart';
import '../support/render_frames.dart';

void main() {
  test('a pressure reversal covers the center and the rounded turning tip', () {
    final ink = MapInkData(
      color: 0xff000000,
      highlighter: false,
      fillOpacity: 0,
      points: Float32List.fromList([10, 10, 2, 20, 10, 6, 10, 10, 2]),
    );
    final path = Path()..addPolygon(mapInkShapes(ink, Offset.zero).strokes.single.line, true);
    expect(path.contains(const Offset(19, 10)), isTrue);
    expect(path.contains(const Offset(22, 10)), isTrue);
    expect(path.contains(const Offset(24, 10)), isFalse);
  });

  test('retained marker ink preserves black and changes overlap without a revision change', () async {
    final frame = infinite(
      [],
      assistantRevision: BigInt.one,
      images: [
        EmbedFrame(
          id: 4,
          assetId: 0,
          name: '',
          rect: Float64List.fromList([0, 0, 60, 60]),
          kind: EmbedKind.mindMap,
          textStamp: 0,
          pageWidth: 60,
          damaged: false,
          selected: false,
          fullLength: false,
          seeThrough: true,
          mapRevision: BigInt.one,
        ),
      ],
    );
    final images = EmbedImages((_) => null)..readMindMap = (_, _) => markerMap();
    addTearDown(images.dispose);
    expect(images.prepareMaps(frame, null), isTrue);
    for (final overlap in [HighlighterOverlap.blend, HighlighterOverlap.darken, HighlighterOverlap.blend]) {
      final recorder = PictureRecorder();
      images.paintMap(Canvas(recorder), frame.pinnedEmbeds.single, 1, overlap);
      final picture = recorder.endRecording();
      addTearDown(picture.dispose);
      final image = await picture.toImage(60, 60);
      addTearDown(image.dispose);
      final data = (await image.toByteData())!;
      int pixel(int y) => data.getUint32((60 * y + 20) * 4);
      expect(pixel(30), 0x000000ff);
      expect(pixel(40), overlap == HighlighterOverlap.blend ? equals(pixel(12)) : lessThan(pixel(12)));
    }
  });

  test('dashes retain phase and solid tips, pressure keeps both endpoint widths', () {
    final dashes = mapInkShapes(
      MapInkData(
        color: 0xff000000,
        highlighter: false,
        fillOpacity: 0,
        dash: const MapDashData(phase: 1, solidFrom: 1, fitted: true),
        points: Float32List.fromList([0, 0, 2, 9, 0, 2, 18, 0, 2]),
      ),
      Offset.zero,
    ).strokes.toList();
    expect(dashes.first.line, [Offset.zero, const Offset(4, 0)]);
    expect(dashes.last.line, [const Offset(9, 0), const Offset(18, 0)]);
    final pressure = mapInkShapes(
      MapInkData(color: 0xff000000, highlighter: false, fillOpacity: 0, points: Float32List.fromList([0, 0, 2, 10, 0, 6])),
      Offset.zero,
    ).strokes.single;
    expect(pressure.line, containsAll([const Offset(0, 1), const Offset(10, 3), const Offset(10, -3), const Offset(0, -1)]));
  });

  test('fitted fragments stay on their original line and unfitted pen curves preserve knots', () {
    final points = Float32List.fromList([0, 0, 12, 10, 4, 12, 20, 0, 12]);
    List<Offset> path(bool fitted) => mapInkShapes(
      MapInkData(
        color: 0xff000000,
        highlighter: false,
        fillOpacity: 0,
        dash: MapDashData(phase: 0, fitted: fitted),
        points: points,
      ),
      Offset.zero,
    ).strokes.single.line;
    expect(path(true), [Offset.zero, const Offset(10, 4), const Offset(20, 0)]);
    expect(path(false), contains(const Offset(10, 4)));
    expect(path(false).length, greaterThan(3));
  });

  test('heading location stays independent of ordered local items', () {
    final layers = mapLayers(sampleMap(heading: 'Root')).toList();
    expect(layers.whereType<MapLabel>().single.clip.topLeft, const Offset(104, 4));
    expect(layers.whereType<MapPicture>().single.clip.topLeft, const Offset(10, 10));
    expect(layers.last, isA<MapShapes>());
  });

  test('a missing thumbnail photo leaves the following stroke visible', () async {
    final recorder = PictureRecorder();
    paintMindMap(Canvas(recorder), const Rect.fromLTWH(0, 0, 160, 60), sampleMap(), image: (_, _) => null);
    final picture = recorder.endRecording();
    addTearDown(picture.dispose);
    final image = await picture.toImage(160, 60);
    addTearDown(image.dispose);
    final data = (await image.toByteData())!;
    expect(data.getUint32((30 * 160 + 30) * 4), 0xff0000ff);
  });

  test('map gaps expose earlier pixels while photos and ink keep their order', () async {
    final source = PictureRecorder();
    Canvas(source).drawColor(const Color(0xff0000ff), BlendMode.src);
    final photo = source.endRecording();
    final image = await photo.toImage(4, 4);
    addTearDown(photo.dispose);
    addTearDown(image.dispose);
    final recorder = PictureRecorder();
    final canvas = Canvas(recorder)..drawColor(const Color(0xff00ff00), BlendMode.src);
    paintMindMap(
      canvas,
      const Rect.fromLTWH(4, 8, 320, 120),
      sampleMap(),
      image: (id, side) {
        expect((id, side), (8, 80));
        return image;
      },
    );
    final picture = recorder.endRecording();
    final result = await picture.toImage(330, 140);
    addTearDown(picture.dispose);
    addTearDown(result.dispose);
    final rgba = (await result.toByteData())!;
    int pixel(int x, int y) => rgba.getUint32((y * 330 + x) * 4);
    expect(pixel(64, 48), 0x0000ffff);
    expect(pixel(64, 68), 0xff0000ff);
    expect(pixel(164, 48), 0x00ff00ff);
    expect(pixel(164, 68), isNot(0x00ff00ff));
    expect(pixel(264, 48), isNot(0x00ff00ff));
  });

  test('a new map revision invalidates a still frame and an expired read cannot replace the visible map', () {
    FrameOut frame(int stamp) => infinite(
      [],
      assistantRevision: BigInt.one,
      images: [
        EmbedFrame(
          id: 4,
          assetId: 0,
          name: '',
          rect: Float64List.fromList([0, 0, 160, 60]),
          kind: EmbedKind.mindMap,
          textStamp: 0,
          pageWidth: 160,
          damaged: false,
          selected: false,
          fullLength: false,
          seeThrough: true,
          mapRevision: BigInt.from(stamp),
        ),
      ],
    );
    final first = frame(1), second = frame(2);
    expect(sameFrame(first, frame(1)), isTrue);
    expect(sameFrame(first, second), isFalse);
    var reads = 0;
    final map = sampleMap();
    final images = EmbedImages((_) => null)..readMindMap = (_, _) => ++reads == 1 ? map : null;
    addTearDown(images.dispose);
    expect(images.prepareMaps(first, null), isTrue);
    expect(images.prepareMaps(frame(1), first), isTrue);
    expect(reads, 1);
    expect(images.prepareMaps(second, first), isFalse);
    expect(images.mapOf(first.pinnedEmbeds.single), same(map));
    expect(images.mapOf(second.pinnedEmbeds.single), isNull);
  });

  MapTopicOut topic(
    int id,
    Rect box,
    String heading,
    double size, {
    List<int> children = const [],
    List<MapItemOut> items = const [],
    ((double, double), (double, double))? connector,
  }) => MapTopicOut(
    id: id,
    heading: heading,
    headingAt: (12, 12),
    headingSize: size,
    centered: true,
    rect: (box.left, box.top, box.width, box.height),
    side: BranchSide.right,
    collapsed: false,
    childCount: children.length,
    children: Uint32List.fromList(children),
    connectorEndpoints: connector,
    items: items,
  );
  MindMapOut trip({List<MapItemOut> items = const []}) => MindMapOut(
    root: 1,
    layout: MapLayout.twoSided,
    bounds: (-24, -84, 700, 248),
    topics: [
      topic(1, const Rect.fromLTWH(0, 0, 198, 74), 'Japan trip', 23, children: [2, 3], items: items),
      topic(2, const Rect.fromLTWH(300, -60, 158, 56), 'Food', 18, children: [4], connector: ((178, 37), (316, -32))),
      topic(3, const Rect.fromLTWH(300, 80, 158, 56), 'Places', 18, connector: ((178, 37), (316, 108))),
      topic(4, const Rect.fromLTWH(527, -55, 129, 46), 'Ramen', 16, connector: ((442, -32), (540, -32))),
    ],
  );

  test('each branch keeps one color through its cards and connectors', () {
    final looks = mapLooks(trip());
    expect([for (var id = 1; id <= 4; id++) looks[id]!.depth], [0, 1, 1, 2]);
    expect(looks[4]!.line, looks[2]!.line);
    expect(looks[3]!.line, isNot(looks[2]!.line));
    expect(looks[4]!.fill, isNot(looks[2]!.fill));
    final lines = (mapLayers(trip()).first as MapShapes).shapes.toList();
    expect([for (final line in lines) line.color], [looks[2]!.line, looks[3]!.line, looks[4]!.line]);
    expect(lines.first.line.first, const Offset(202, 121));
    expect(lines.first.line.last, const Offset(340, 52));
    expect(lines.first.line.length, greaterThan(8));
    expect(lines.last.line, hasLength(2));
  });

  test('the central topic stays readable once it holds notes, pictures or ink', () {
    final bare = mapLooks(trip())[1]!;
    final noted = mapLooks(
      trip(
        items: const [
          MapItemOut(
            id: 9,
            content: MapContentData(text: MapTextData(text: 'Spring', rect: (12, 40, 90, 24))),
          ),
        ],
      ),
    )[1]!;
    double contrast(Color a, Color b) {
      final light = [a.computeLuminance() + .05, b.computeLuminance() + .05]..sort();
      return light.last / light.first;
    }

    expect(contrast(bare.fill, bare.ink), greaterThan(7));
    expect(contrast(noted.fill, mapTextStyle.color!), greaterThan(7));
    expect(contrast(noted.fill, noted.ink), greaterThan(7));
  });

  test('a heading sits in the middle of its card and its draft grows around it', () {
    final root = trip().topics.first;
    final box = mapHeadingBox(root);
    expect(box.center.dx, 99);
    expect(box.center.dy, closeTo(37, 0.6));
    final draft = mapHeadingBox(root, 'Japan trip with everyone from the office in the spring');
    expect(draft.width, 300);
    expect(draft.center.dx, 99);
    expect(draft.height, greaterThan(box.height));
  });

  test('a topic below another joins it with a curve that runs down', () {
    final down = mapCurve(Offset.zero, const Offset(40, 200), vertical: true);
    expect(down[1].dx.abs(), lessThan(down[1].dy));
    final across = mapCurve(Offset.zero, const Offset(200, 40), vertical: false);
    expect(across[1].dy, lessThan(across[1].dx));
    expect((down.last, across.last), (const Offset(40, 200), const Offset(200, 40)));
  });
}
