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

final class MoveTopic extends MapCommand {
  const MoveTopic(this.topic, {required this.by});

  final MapBranch topic;
  final (double, double) by;
}

final class MoveTopicBeside extends MapCommand {
  const MoveTopicBeside(this.topic, this.sibling, {this.after = false});

  final MapBranch topic;
  final MapBranch sibling;
  final bool after;
}

final class ReparentTopic extends MapCommand {
  const ReparentTopic(this.topic, this.parent);

  final MapBranch topic;
  final MapBranch parent;
}

final class CollapseTopic extends MapCommand {
  const CollapseTopic(this.topic);

  final MapBranch topic;
}

final class ExpandTopic extends MapCommand {
  const ExpandTopic(this.topic);

  final MapBranch topic;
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
    final topics = switch (request) {
      CreateMap() => const <MapBranch>[],
      AddTopic(:final parent) => [parent],
      RenameTopic(:final topic) || MoveTopic(:final topic) || CollapseTopic(:final topic) || ExpandTopic(:final topic) => [topic],
      MoveTopicBeside(:final topic, :final sibling) => [topic, sibling],
      ReparentTopic(:final topic, :final parent) => [topic, parent],
    };
    if (topics.any((topic) => !identical(topic._access, this))) return const MapResult(MapStatus.refused);
    final engine = _session._engine;
    final generation = _session._generation;
    MapCheck change(List<MapStep> steps) => engine.checkMap(generation, _target, steps, (at: null, room: null));
    MapCheck branch(MapBranchAction action, MapBranch topic, {MapBranch? target, (double, double)? by}) => engine
        .checkMapBranch(generation, _target!, (action: action, topic: topic._row.id, target: target?._row.id, by: by));
    final check = switch (request) {
      CreateMap(:final root, :final at) => engine.checkMap(
        generation,
        null,
        _steps(root, MapAction.root, 0),
        (at: at, room: at == null ? _session._room?.call() : null),
      ),
      AddTopic(:final parent, :final topic) => change(_steps(topic, MapAction.add, parent._row.id)),
      RenameTopic(:final topic, :final heading) => change([
        (action: MapAction.rename, target: topic._row.id, heading: heading),
      ]),
      MoveTopic(:final topic, :final by) => branch(MapBranchAction.move, topic, by: by),
      MoveTopicBeside(:final topic, :final sibling, :final after) => branch(
        after ? MapBranchAction.after : MapBranchAction.before,
        topic,
        target: sibling,
      ),
      ReparentTopic(:final topic, :final parent) => branch(MapBranchAction.reparent, topic, target: parent),
      CollapseTopic(:final topic) => branch(MapBranchAction.collapse, topic),
      ExpandTopic(:final topic) => branch(MapBranchAction.expand, topic),
    };
    final approval = check.approval;
    if (approval == null) {
      final refusal = _refusal<MapPreview>(check.problem!, check.topic);
      return request is! CreateMap && refusal.status == MapStatus.failed
          ? MapResult(MapStatus.invalid, fault: refusal.fault)
          : refusal;
    }
    _latest?.cancel();
    final preview = _latest = MapPreview._(
      this,
      need,
      approval,
      List.unmodifiable(check.topics),
      check.landing,
      check.revealsHidden,
    );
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
  MapPreview._(this._access, this._need, this._approval, this._topics, this._landing, this._revealsHidden);

  final MapAccess _access;
  final MapGrant _need;
  final MapApproval _approval;
  final List<MapPreviewTopic> _topics;
  final MapLanding? _landing;
  final bool _revealsHidden;
  MapResult<MapTopicRef>? _result;

  bool get _readable => _access._denied(_need) == null;
  List<MapPreviewTopic> get topics => _readable ? _topics : const [];
  MapLanding? get landing => _readable ? _landing : null;
  bool get revealsHidden => _readable && _revealsHidden;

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
