import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../canvas/app/canvas_session.dart' show MapPreview;
import '../canvas/app/map_requests.dart';
import '../canvas/render/mind_map.dart';
import '../src/rust/api.dart' show BranchSide, MapContentData, MapItemOut, MapLayout, MapTopicOut, MindMapOut;

const _mostHeight = 240.0;
const _margin = 8.0;

String mapRefusal(MapStatus status) => switch (status) {
  MapStatus.busy => 'Finish the current canvas action, then try again.',
  MapStatus.stale => 'The canvas changed. Ask again.',
  MapStatus.noRoom => 'There is no room for this map here. Move the view and try again.',
  MapStatus.cancelled => 'This change was cancelled.',
  MapStatus.refused => 'This change is no longer allowed.',
  _ => 'The change could not be made.',
};

class NativeMapPreview extends StatelessWidget {
  const NativeMapPreview(this.preview, {super.key});

  final MapPreview preview;

  @override
  Widget build(BuildContext context) {
    final topics = preview.topics;
    if (topics.isEmpty) return const SizedBox.shrink();
    final map = _shown(topics);
    final looks = {
      for (final (index, topic) in topics.indexed)
        index: mapTopicLook(depth: topic.depth, primary: topic.primary, bare: topic.items == 0),
    };
    final removed = preview.removed;
    final notes = [
      if (removed != null) 'Removes “${removed.heading}” from “${removed.parent}”.',
      if (preview.revealsHidden) 'This also shows topics that are folded now.',
      if (topics.any((topic) => topic.items > 0)) 'Notes and pictures stay but are not drawn here.',
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: _mostHeight),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Semantics(
              image: true,
              label: _spoken(topics),
              child: CustomPaint(
                size: mapRect(map.bounds).size,
                painter: _MapPainter(map, looks),
              ),
            ),
          ),
        ),
        for (final note in notes)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(note, style: Theme.of(context).textTheme.bodySmall),
          ),
      ],
    );
  }
}

String _spoken(List<MapPreviewTopic> topics) {
  final lines = <String>[];
  void read(int index) {
    final topic = topics[index];
    final parent = topic.parent;
    lines.add(parent == null ? topic.heading : '${topic.heading}, under ${topics[parent].heading}');
    for (final (child, other) in topics.indexed) {
      if (other.parent == index) read(child);
    }
  }

  read(0);
  return 'Mind map preview. ${lines.join('. ')}.';
}

MindMapOut _shown(List<MapPreviewTopic> topics) {
  final bounds = topics
      .map((topic) => mapRect(topic.rect))
      .reduce((all, one) => all.expandToInclude(one))
      .inflate(_margin);
  return MindMapOut(
    root: 0,
    layout: MapLayout.twoSided,
    bounds: (bounds.left, bounds.top, bounds.width, bounds.height),
    topics: [
      for (final (index, topic) in topics.indexed)
        MapTopicOut(
          id: index,
          heading: topic.heading,
          headingAt: topic.headingAt,
          headingSize: topic.headingSize,
          centered: topic.centered,
          rect: topic.rect,
          connectorEndpoints: topic.connector,
          side: BranchSide.right,
          collapsed: topic.collapsed,
          childCount: 0,
          children: Uint32List(0),
          items: [for (var item = 0; item < topic.items; item++) MapItemOut(id: item, content: const MapContentData())],
        ),
    ],
  );
}

class _MapPainter extends CustomPainter {
  const _MapPainter(this.map, this.looks);

  final MindMapOut map;
  final Map<int, MapLook> looks;

  @override
  void paint(Canvas canvas, Size size) =>
      paintMindMap(canvas, Offset.zero & size, map, looks: looks, image: (_, _) => null);

  @override
  bool shouldRepaint(_MapPainter old) => old.map != map;
}
