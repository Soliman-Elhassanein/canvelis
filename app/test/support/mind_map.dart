import 'dart:typed_data';

import 'package:canvelis/src/rust/api.dart';

MindMapOut sampleMap({String heading = ''}) => MindMapOut(
  root: 1,
  layout: MapLayout.twoSided,
  bounds: (-100, 0, 160, 60),
  topics: [
    MapTopicOut(
      id: 1,
      heading: heading,
      headingAt: (4, 4),
      rect: (0, 0, 60, 60),
      side: BranchSide.right,
      collapsed: false,
      childCount: 1,
      children: Uint32List.fromList([2]),
      items: const [],
    ),
    MapTopicOut(
      id: 2,
      heading: '',
      headingAt: (4, 4),
      rect: (-100, 0, 60, 60),
      side: BranchSide.left,
      collapsed: true,
      childCount: 1,
      children: Uint32List(0),
      connectorEndpoints: ((0, 30), (-40, 30)),
      items: [
        MapItemOut(
          id: 3,
          content: MapContentData(photo: MapPhotoData(assetId: 8, rect: (10, 10, 40, 40))),
        ),
        MapItemOut(
          id: 4,
          content: MapContentData(
            ink: MapInkData(
              color: 0xffff0000,
              highlighter: false,
              fillOpacity: 0,
              points: Float32List.fromList([10, 30, 6, 50, 30, 6]),
            ),
          ),
        ),
      ],
    ),
  ],
);

MindMapOut markerMap() {
  MapItemOut mark(int id, List<double> points) => MapItemOut(
    id: id,
    content: MapContentData(
      ink: MapInkData(
        color: id == 2 ? 0xff000000 : 0xffffff00,
        highlighter: id != 2,
        fillOpacity: 0,
        points: Float32List.fromList(points),
      ),
    ),
  );
  return MindMapOut(
    root: 1,
    layout: MapLayout.twoSided,
    bounds: (0, 0, 60, 60),
    topics: [
      MapTopicOut(
        id: 1,
        heading: '',
        headingAt: (4, 4),
        rect: (0, 0, 60, 60),
        side: BranchSide.right,
        collapsed: false,
        childCount: 0,
        children: Uint32List(0),
        items: [
          mark(2, [10, 30, 6, 50, 30, 6]),
          mark(3, [20, 5, 8, 20, 55, 8]),
          mark(4, [20, 20, 8, 20, 50, 8]),
        ],
      ),
    ],
  );
}
