import 'dart:async';

import 'canvas_controller.dart';
import 'canvas_session.dart';
import 'map_requests.dart';
import 'ports.dart';

const _mostWatches = 16;
const _mostDocumentWatches = 256;
const _mostHeadingBytes = 256;

enum MapPlatform { android, ios, linux, macos, windows }

enum MapScope { document, branch, selection }

enum MapAnswer { branch, bounds, landing, preview }

enum MapUnit { screen, map }

enum MapFieldType { topic, tree, text, point, flag, changes, layout }

final class MapField {
  const MapField(this.name, this.type, {this.optional = false, this.topics, this.bytes, this.unit});

  const MapField.topic(String name) : this(name, MapFieldType.topic);

  const MapField.point(String name, MapUnit unit, {bool optional = false})
    : this(name, MapFieldType.point, unit: unit, optional: optional);

  const MapField.tree(String name)
    : this(name, MapFieldType.tree, topics: mostDraftTopics, bytes: _mostHeadingBytes);

  final String name;
  final MapFieldType type;
  final bool optional;
  final int? topics;
  final int? bytes;
  final MapUnit? unit;
}

final class MapOperation<I extends Object, O extends Object> {
  const MapOperation(
    this.id,
    this.version, {
    required this.needs,
    required this.scope,
    required this.fields,
    required this.answer,
    required this.failures,
    required this._run,
    this.answerUnit,
    this.platforms = const {...MapPlatform.values},
  });

  final String id;
  final int version;
  final Set<MapGrant> needs;
  final MapScope scope;
  final List<MapField> fields;
  final MapAnswer answer;
  final MapUnit? answerUnit;
  final Set<MapStatus> failures;
  final Set<MapPlatform> platforms;
  final MapResult<O> Function(MapAccess access, I input) _run;

  bool get needsApproval => answer == MapAnswer.preview;

  MapResult<O> _start(MapAccess access, Object input) =>
      input is I ? _run(access, input) : MapResult(MapStatus.invalid);
}

const _reading = {MapStatus.unsupported, MapStatus.refused, MapStatus.stale, MapStatus.invalid};
const _editing = {
  MapStatus.unsupported,
  MapStatus.refused,
  MapStatus.stale,
  MapStatus.invalid,
  MapStatus.busy,
  MapStatus.cancelled,
  MapStatus.failed,
};
const _edits = {MapGrant.read, MapGrant.edit};
const _newMap = [
  MapField.tree('root'),
  MapField.point('at', MapUnit.screen, optional: true),
  MapField('layout', MapFieldType.layout, optional: true),
];

MapResult<MapBranch> _readSelection(MapAccess access, () _) => access.selected();
MapResult<MapBranch> _readBranch(MapAccess access, () _) => access.read();
MapResult<MapBounds> _readBounds(MapAccess access, MapBranch topic) => access.bounds(topic);
MapResult<MapLanding> _findPlace(MapAccess access, CreateMap request) => access.place(request);
MapResult<MapPreview> _propose(MapAccess access, MapCommand command) => access.preview(command);

const readSelection = MapOperation<(), MapBranch>(
  'map.selection',
  1,
  needs: {MapGrant.read},
  scope: MapScope.selection,
  fields: [],
  answer: MapAnswer.branch,
  failures: _reading,
  run: _readSelection,
);

const readBranch = MapOperation<(), MapBranch>(
  'map.branch',
  1,
  needs: {MapGrant.read},
  scope: MapScope.branch,
  fields: [],
  answer: MapAnswer.branch,
  failures: _reading,
  run: _readBranch,
);

const readBounds = MapOperation<MapBranch, MapBounds>(
  'map.bounds',
  1,
  needs: {MapGrant.read},
  scope: MapScope.branch,
  fields: [MapField.topic('topic')],
  answer: MapAnswer.bounds,
  answerUnit: MapUnit.screen,
  failures: {..._reading, MapStatus.busy, MapStatus.failed},
  run: _readBounds,
);

const findPlace = MapOperation<CreateMap, MapLanding>(
  'map.placement',
  1,
  needs: {MapGrant.create},
  scope: MapScope.document,
  fields: _newMap,
  answer: MapAnswer.landing,
  answerUnit: MapUnit.screen,
  failures: {..._reading, MapStatus.noRoom, MapStatus.failed},
  run: _findPlace,
);

const createMap = MapOperation<CreateMap, MapPreview>(
  'map.create',
  1,
  needs: {MapGrant.create},
  scope: MapScope.document,
  fields: _newMap,
  answer: MapAnswer.preview,
  failures: {..._editing, MapStatus.noRoom},
  run: _propose,
);

const addTopic = MapOperation<AddTopic, MapPreview>(
  'map.add_topic',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField.topic('parent'), MapField.tree('topic')],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const renameTopic = MapOperation<RenameTopic, MapPreview>(
  'map.rename_topic',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField.topic('topic'), MapField('heading', MapFieldType.text, bytes: _mostHeadingBytes)],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const moveTopic = MapOperation<MoveTopic, MapPreview>(
  'map.move_topic',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField.topic('topic'), MapField.point('by', MapUnit.map)],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const moveTopicBeside = MapOperation<MoveTopicBeside, MapPreview>(
  'map.move_topic_beside',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [
    MapField.topic('topic'),
    MapField.topic('sibling'),
    MapField('after', MapFieldType.flag, optional: true),
  ],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const reparentTopic = MapOperation<ReparentTopic, MapPreview>(
  'map.reparent_topic',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField.topic('topic'), MapField.topic('parent')],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const collapseTopic = MapOperation<CollapseTopic, MapPreview>(
  'map.collapse_topic',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField.topic('topic')],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const expandTopic = MapOperation<ExpandTopic, MapPreview>(
  'map.expand_topic',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField.topic('topic')],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const removeTopic = MapOperation<RemoveTopic, MapPreview>(
  'map.remove_topic',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField.topic('topic')],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const changeTopics = MapOperation<ChangeTopics, MapPreview>(
  'map.change_topics',
  1,
  needs: _edits,
  scope: MapScope.branch,
  fields: [MapField('changes', MapFieldType.changes, topics: mostDraftTopics, bytes: _mostHeadingBytes)],
  answer: MapAnswer.preview,
  failures: _editing,
  run: _propose,
);

const mapOperations = <MapOperation>[
  readSelection,
  readBranch,
  readBounds,
  findPlace,
  createMap,
  addTopic,
  renameTopic,
  moveTopic,
  moveTopicBeside,
  reparentTopic,
  collapseTopic,
  expandTopic,
  removeTopic,
  changeTopics,
];

typedef MapCommit = ({bool own});

final class MapRegistry {
  MapRegistry(
    MapEngine engine,
    CanvasController controller, {
    required this._platform,
    required BigInt? Function() shown,
    required void Function(MapTopicRef) changed,
    MapRoom Function()? room,
    MapSelection? Function()? selected,
    MapResult<MapBounds> Function(int map, Set<int> topics)? bounds,
    NewMapLayout Function()? layout,
    Iterable<MapOperation> operations = mapOperations,
  }) {
    for (final operation in operations) {
      if (_operations.containsKey(operation.id)) throw ArgumentError.value(operation.id, 'operations', 'registered twice');
      _operations[operation.id] = operation;
    }
    session = CanvasSession(
      engine,
      controller,
      shown: () => _telling ? null : shown(),
      changed: changed,
      room: room,
      selected: selected,
      bounds: bounds,
      layout: layout,
      committed: _publish,
    );
  }

  final MapPlatform? _platform;
  final _operations = <String, MapOperation>{};
  final _watches = <MapWatch>{};
  bool _telling = false;
  late final CanvasSession session;

  MapClient open(Set<MapGrant> grants, {MapSelection? branch}) =>
      MapClient._(this, session.grant(grants, branch: branch));

  void close() {
    session.close();
    _watches.clear();
  }

  void _publish(int map, MapAccess by) {
    final due = [..._watches];
    if (due.isNotEmpty) scheduleMicrotask(() => _tell(due, map, by));
  }

  void _tell(List<MapWatch> due, int map, MapAccess by) {
    _telling = true;
    for (final watch in due) {
      if (!_watches.contains(watch) || !watch._follows(map, by)) continue;
      try {
        watch._listener((own: identical(watch._client._access, by)));
      } catch (error, stack) {
        watch.cancel();
        Zone.current.handleUncaughtError(error, stack);
      }
    }
    _telling = false;
  }
}

final class MapClient {
  MapClient._(this._registry, this._access);

  final MapRegistry _registry;
  final MapAccess _access;

  List<MapOperation> discover() => [
    for (final operation in _registry._operations.values)
      if (_denied(operation) == null) operation,
  ];

  MapResult<MapOperation> find(String id, int version) {
    final operation = _registry._operations[id];
    if (operation == null || operation.version != version) return const MapResult(MapStatus.unsupported);
    return switch (_denied(operation)) {
      null => MapResult(MapStatus.ready, value: operation),
      MapStatus.refused => const MapResult(MapStatus.unsupported),
      final denied => MapResult(denied),
    };
  }

  MapResult<O> call<I extends Object, O extends Object>(MapOperation<I, O> operation, I input) {
    final denied = _denied(operation);
    return denied == null ? operation._start(_access, input) : MapResult(denied);
  }

  MapStatus? _denied(MapOperation operation) {
    if (!identical(_registry._operations[operation.id], operation) ||
        !operation.platforms.contains(_registry._platform)) {
      return MapStatus.unsupported;
    }
    final denied = _access.denies(operation.needs, branch: operation.scope != MapScope.document);
    if (denied != null || operation.scope != MapScope.selection) return denied;
    final selected = _access.selected().status;
    return selected == MapStatus.ready ? null : selected;
  }

  MapResult<MapWatch> watch(void Function(MapCommit) listener) {
    final all = _registry._watches;
    if (!_access.live ||
        all.length == _mostDocumentWatches ||
        all.where((watch) => identical(watch._client, this)).length == _mostWatches) {
      return const MapResult(MapStatus.refused);
    }
    final watch = MapWatch._(this, listener);
    all.add(watch);
    return MapResult(MapStatus.ready, value: watch);
  }

  void close() {
    _access.revoke();
    _registry._watches.removeWhere((watch) => identical(watch._client, this));
  }
}

final class MapWatch {
  MapWatch._(this._client, this._listener);

  final MapClient _client;
  final void Function(MapCommit) _listener;

  bool _follows(int map, MapAccess by) =>
      identical(_client._access, by) ? _client._access.live : _client._access.follows(map);

  void cancel() => _client._registry._watches.remove(this);
}
