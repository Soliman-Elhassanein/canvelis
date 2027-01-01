import 'canvas_controller.dart';
import 'map_requests.dart';
import 'ports.dart';

const _mostSteps = 32;

sealed class MapCommand {
  const MapCommand();
}

final class CreateMap extends MapCommand {
  const CreateMap(this.root, {this.at});

  final MapDraft root;
  final (double, double)? at;
}

final class AddTopic extends MapCommand {
  const AddTopic(this.parent, this.topic);

  final MapBranch parent;
  final MapDraft topic;
}

final class RenameTopic extends MapCommand {
  const RenameTopic(this.topic, this.heading);

  final MapBranch topic;
  final String heading;
}

final class CanvasSession {
  CanvasSession(this._engine, this._controller, {required this._shown, required this._changed, this._room})
    : _generation = _engine.canvasGeneration();

  final MapEngine _engine;
  final CanvasController _controller;
  final BigInt? Function() _shown;
  final void Function(MapTopicRef) _changed;
  final MapRoom Function()? _room;
  final BigInt _generation;
  bool _closed = false;

  bool get open => !_closed && _engine.canvasGeneration() == _generation;

  void close() => _closed = true;

  int? start(BigInt revision, {(double, double)? at}) =>
      open ? _controller.addMindMap(revision, 'Mind map', at: at) : null;

  int? write(int? Function() change) {
    final result = open ? change() : null;
    if (result != null) _controller.edited();
    return result;
  }

  MapAccess grant(Set<MapGrant> grants, {({int map, int topic})? branch}) {
    final source = branch == null ? null : _engine.sourceRevision(branch.map);
    final target = source == null || !open ? null : (map: branch!.map, source: source, topic: branch.topic);
    return MapAccess._(this, Set.unmodifiable(grants), target);
  }

  MapResult<MapTopicRef> accept(MapPreview preview) {
    if (!identical(preview._access._session, this)) return const MapResult(MapStatus.refused);
    if (preview._result case final result?) return result;
    if (preview._access._denied(preview._need) case final denied?) return preview._result = MapResult(denied);
    final revision = _shown();
    if (revision == null) return const MapResult(MapStatus.busy);
    final (applied, problem) = preview._approval.apply(revision);
    if (applied == null) {
      final result = _refusal<MapTopicRef>(problem!, null);
      if (result.status == MapStatus.stale) preview._result = result;
      return result;
    }
    final result = preview._result = MapResult(MapStatus.applied, value: applied);
    _controller.edited();
    _changed(applied);
    return result;
  }
}

final class MapAccess {
  MapAccess._(this._session, this._grants, this._target);

  final CanvasSession _session;
  final Set<MapGrant> _grants;
  final MapTopicRef? _target;
  bool _revoked = false;
  MapPreview? _latest;

  void revoke() => _revoked = true;

  MapStatus? _denied(MapGrant need) => _revoked || !_grants.contains(need)
      ? MapStatus.refused
      : _session.open
      ? null
      : MapStatus.stale;

  MapResult<MapBranch> read() {
    if (_denied(MapGrant.read) case final denied?) return MapResult(denied);
    final target = _target;
    if (target == null) return const MapResult(MapStatus.refused);
    final engine = _session._engine;
    final rows = engine.mapBranch(target);
    if (rows == null) {
      final current = engine.sourceRevision(target.map) == target.source;
      return MapResult(current ? MapStatus.unsupported : MapStatus.stale);
    }
    final branches = <int, MapBranch>{};
    for (final row in rows) {
      final branch = branches[row.id] = MapBranch._(this, row);
      branches[row.parent]?._children.add(branch);
    }
    return MapResult(MapStatus.ready, value: branches[target.topic]);
  }

  MapResult<MapPreview> preview(MapCommand request) {
    final need = request is CreateMap ? MapGrant.create : MapGrant.edit;
    if (_denied(need) case final denied?) return MapResult(denied);
    final topic = switch (request) {
      CreateMap() => null,
      AddTopic(:final parent) => parent,
      RenameTopic(:final topic) => topic,
    };
    if (topic != null && !identical(topic._access, this)) return const MapResult(MapStatus.refused);
    final check = _session._engine.checkMap(
      _session._generation,
      topic == null ? null : _target,
      switch (request) {
        CreateMap(:final root) => _steps(root, MapAction.root, 0),
        AddTopic(:final parent, :final topic) => _steps(topic, MapAction.add, parent._row.id),
        RenameTopic(:final topic, :final heading) => [(action: MapAction.rename, target: topic._row.id, heading: heading)],
      },
      switch (request) {
        CreateMap(at: final at?) => (at: at, room: null),
        CreateMap() => (at: null, room: _session._room?.call()),
        _ => (at: null, room: null),
      },
    );
    final approval = check.approval;
    if (approval == null) return _refusal(check.problem!, check.topic);
    _latest?.cancel();
    final preview = _latest = MapPreview._(this, need, approval, List.unmodifiable(check.topics), check.landing);
    return MapResult(MapStatus.ready, value: preview);
  }
}

final class MapBranch {
  MapBranch._(this._access, this._row);

  final MapAccess _access;
  final MapRow _row;
  final _children = <MapBranch>[];

  bool get _readable => _access._denied(MapGrant.read) == null;
  String get heading => _readable ? _row.heading : '';
  bool get collapsed => _readable && _row.collapsed;
  List<MapBranch> get children => _readable ? List.unmodifiable(_children) : const [];
}

final class MapPreview {
  MapPreview._(this._access, this._need, this._approval, this._topics, this._landing);

  final MapAccess _access;
  final MapGrant _need;
  final MapApproval _approval;
  final List<MapPreviewTopic> _topics;
  final MapLanding? _landing;
  MapResult<MapTopicRef>? _result;

  bool get _readable => _access._denied(_need) == null;
  List<MapPreviewTopic> get topics => _readable ? _topics : const [];
  MapLanding? get landing => _readable ? _landing : null;

  void cancel() => _result ??= const MapResult(MapStatus.cancelled);
}

List<MapStep> _steps(MapDraft root, MapAction action, int target) {
  final steps = <MapStep>[];
  void add(MapDraft draft, MapAction action, int target) {
    if (steps.length > _mostSteps) return;
    steps.add((action: action, target: target, heading: draft.heading));
    final parent = -steps.length;
    for (final child in draft.children) {
      add(child, MapAction.add, parent);
    }
  }

  add(root, action, target);
  return steps;
}

MapResult<T> _refusal<T>(MapProblem problem, int? topic) => MapResult(
  switch (problem) {
    MapProblem.busy => MapStatus.busy,
    MapProblem.stale => MapStatus.stale,
    MapProblem.place => MapStatus.failed,
    MapProblem.room => MapStatus.noRoom,
    _ => MapStatus.invalid,
  },
  fault: (problem: problem, topic: topic),
);
