enum MapGrant { read, edit, create }

enum MapStatus { ready, applied, cancelled, stale, refused, unsupported, invalid, busy, noRoom, failed }

enum MapProblem { busy, stale, request, size, heading, repeated, topic, place, room }

typedef MapFault = ({MapProblem problem, int? topic});

final class MapResult<T> {
  const MapResult(this.status, {this.value, this.fault});

  final MapStatus status;
  final T? value;
  final MapFault? fault;
}

final class MapDraft {
  const MapDraft(this.heading, [this.children = const []]);

  final String heading;
  final List<MapDraft> children;
}

enum MapAction { root, add, rename, delete }

typedef MapStep = ({MapAction action, int target, String heading});

enum MapBranchAction { move, before, after, reparent, collapse, expand }

typedef MapBranchStep = ({MapBranchAction action, int topic, int? target, (double, double)? by});

typedef MapSelection = ({int map, int topic});

typedef MapTopicRef = ({int map, BigInt source, int topic});

typedef MapRow = ({int id, int? parent, String heading, bool collapsed});

typedef MapPreviewTopic = ({
  String heading,
  MapRect rect,
  int? parent,
  bool collapsed,
  int depth,
  int primary,
  (double, double) headingAt,
  double headingSize,
  bool centered,
  ((double, double), (double, double))? connector,
  int items,
});

typedef MapRemoval = ({String heading, String parent});

typedef MapRect = (double, double, double, double);

typedef MapBounds = ({MapRect screen, double screenPerMapUnit});

typedef MapRoom = ({MapRect area, List<MapRect> panels});

enum NewMapLayout { twoSided, horizontal, vertical }

typedef MapSpace = ({(double, double)? at, MapRoom? room, NewMapLayout layout});

typedef MapLanding = ({int? page, MapRect rect});

typedef MapCheck = ({
  List<MapPreviewTopic> topics,
  bool revealsHidden,
  MapLanding? landing,
  MapApproval? approval,
  MapProblem? problem,
  int? topic,
});

abstract interface class MapApproval {
  (MapTopicRef?, MapProblem?) apply(BigInt revision);
}
