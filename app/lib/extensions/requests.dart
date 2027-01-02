import 'dart:convert';
import 'dart:math';

import '../canvas/app/canvas_session.dart';
import '../canvas/app/map_registry.dart';
import '../canvas/app/map_requests.dart';
import 'contract.dart';
import 'json_size.dart';
import 'store.dart';

const scriptMapOperations = <MapOperation>[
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
];

const _version = 1;
const _mostNotice = 200;
const _replyLimit = 64 * 1024;

typedef ExtensionReview = Future<MapResult<MapTopicRef>> Function(MapPreview preview);

final class _Invalid implements Exception {
  const _Invalid([this.problem = MapProblem.request]);

  final MapProblem problem;
}

final class ExtensionRequests {
  ExtensionRequests(
    this._client, {
    this._selected,
    this._fits,
    required this._review,
    required this._preferences,
    required this._initials,
    required this._saved,
    required this._canvas,
    required this._notice,
  });

  final MapClient _client;
  final ExtensionReview _review;
  final bool Function()? _selected;
  final bool Function(int)? _fits;
  bool _lostBranch = false;
  final PreferenceTable _preferences;
  final Map<(String, PreferenceScope), String> _initials;
  final void Function()? _saved;
  final String? _canvas;
  final void Function(String text)? _notice;
  static final _random = Random.secure();
  late final _call = base64Url.encode(List.generate(16, (_) => _random.nextInt(256)));
  final _topics = <String, MapBranch>{};
  bool _declined = false;

  Future<ExtensionReply> answer(ExtensionRequest request) async {
    try {
      if (request.version != _version) return _reply(MapStatus.unsupported);
      switch (request.operation) {
        case 'preference.get':
          return _readPreference(_Fields(request.input, const {'key', 'scope'}));
        case 'preference.set':
          return _writePreference(_Fields(request.input, const {'key', 'value', 'scope'}));
        case 'notice.show':
          return _show(_Fields(request.input, const {'text'}));
      }
      for (final operation in scriptMapOperations) {
        if (operation.id == request.operation && operation.version == request.version) {
          return await _map(operation, request.input);
        }
      }
      return _reply(MapStatus.unsupported);
    } on _Invalid catch (fault) {
      return ExtensionReply(MapStatus.invalid.name, problem: fault.problem.name);
    }
  }

  static ExtensionReply _reply(MapStatus status, [Object? value]) {
    if (jsonBytes(value, limit: _replyLimit) > _replyLimit) throw const _Invalid(MapProblem.size);
    return ExtensionReply(status.name, value: value);
  }

  static ExtensionReply _refused(MapResult<Object> result) =>
      ExtensionReply(result.status.name, problem: result.fault?.problem.name);

  Future<ExtensionReply> _map(MapOperation operation, Map<String, Object?> input) async {
    final fields = _Fields(input, {for (final field in operation.fields) field.name});
    if (operation.scope != MapScope.document) {
      _lostBranch |= _selected?.call() == false;
      if (_lostBranch) return _reply(MapStatus.stale);
    }
    if (operation.needsApproval && _declined) return _reply(MapStatus.cancelled);
    final result = _client.call<Object, Object>(operation, _command(operation, fields));
    final value = result.value;
    if (value == null) return _refused(result);
    if (value is MapBranch) {
      _checkTree(value);
      return ExtensionReply(result.status.name, value: _tree(value));
    }
    if (value is! MapPreview) {
      return _reply(result.status, switch (value) {
        final MapBounds bounds => {..._rect(bounds.screen), 'scale': bounds.screenPerMapUnit},
        final MapLanding landing => {..._rect(landing.rect), 'page': ?landing.page},
        _ => null,
      });
    }
    final reviewed = await _review(value);
    _declined |= reviewed.status == MapStatus.cancelled;
    return _refused(reviewed);
  }

  Object _command(MapOperation operation, _Fields fields) => switch (operation) {
    readSelection || readBranch => (),
    readBounds => _topic(fields, 'topic'),
    findPlace || createMap => CreateMap(_draft(fields.map('root')), at: fields.point('at'), layout: _layout(fields)),
    addTopic => AddTopic(_topic(fields, 'parent'), _draft(fields.map('topic'))),
    renameTopic => RenameTopic(_topic(fields, 'topic'), fields.text('heading')),
    moveTopic => MoveTopic(_topic(fields, 'topic'), by: fields.point('by') ?? (throw const _Invalid())),
    moveTopicBeside => MoveTopicBeside(_topic(fields, 'topic'), _topic(fields, 'sibling'), after: fields.flag('after')),
    reparentTopic => ReparentTopic(_topic(fields, 'topic'), _topic(fields, 'parent')),
    collapseTopic => CollapseTopic(_topic(fields, 'topic')),
    expandTopic => ExpandTopic(_topic(fields, 'topic')),
    _ => throw StateError('No command for ${operation.id}'),
  };

  MapBranch _topic(_Fields fields, String name) {
    return _topics[fields.text(name)] ?? (throw const _Invalid(MapProblem.topic));
  }

  static NewMapLayout? _layout(_Fields fields) {
    final name = fields.optionalText('layout');
    return name == null ? null : NewMapLayout.values.asNameMap()[name] ?? (throw const _Invalid());
  }

  static MapDraft _draft(Map<String, Object?> root) {
    var topics = 0;
    MapDraft read(Map<String, Object?> raw) {
      if (++topics > mostDraftTopics) throw const _Invalid(MapProblem.size);
      final fields = _Fields(raw, const {'heading', 'children'});
      return MapDraft(fields.text('heading'), [for (final child in fields.maps('children')) read(child)]);
    }

    return read(root);
  }

  void _checkTree(MapBranch root) {
    var remaining = _replyLimit;
    var next = _topics.length;
    void visit(MapBranch topic) {
      final children = topic.children;
      remaining -= jsonBytes({
        'id': '$_call/${next++}',
        'heading': topic.heading,
        'collapsed': topic.collapsed,
        'children': const [],
      }, limit: remaining);
      if (children.isNotEmpty) remaining -= children.length - 1;
      if (remaining < 0) throw const _Invalid(MapProblem.size);
      children.forEach(visit);
    }

    visit(root);
  }

  Map<String, Object?> _tree(MapBranch topic) {
    final id = '$_call/${_topics.length}';
    _topics[id] = topic;
    return {
      'id': id,
      'heading': topic.heading,
      'collapsed': topic.collapsed,
      'children': [for (final child in topic.children) _tree(child)],
    };
  }

  static Map<String, Object?> _rect(MapRect rect) => {
    'x': rect.$1,
    'y': rect.$2,
    'width': rect.$3,
    'height': rect.$4,
  };

  (String, {String? canvas})? _place(_Fields fields) {
    final key = fields.text('key');
    if (!PreferenceTable.names(key)) throw const _Invalid();
    return switch (PreferenceScope.values.asNameMap()[fields.optionalText('scope') ?? 'package']) {
      null => throw const _Invalid(),
      PreferenceScope.package => (key, canvas: null),
      PreferenceScope.canvas => _canvas == null ? null : (key, canvas: _canvas),
    };
  }

  ExtensionReply _readPreference(_Fields fields) => switch (_place(fields)) {
    null => _reply(MapStatus.unsupported),
    (final key, :final canvas) => _reply(
      MapStatus.ready,
      _preferences.read(key, canvas: canvas) ??
          _initials[(key, canvas == null ? PreferenceScope.package : PreferenceScope.canvas)],
    ),
  };

  ExtensionReply _writePreference(_Fields fields) {
    final save = _saved;
    if (save == null) return _reply(MapStatus.refused);
    final place = _place(fields);
    if (place == null) return _reply(MapStatus.unsupported);
    final (key, :canvas) = place;
    final value = fields.value('value');
    if (!PreferenceTable.keeps(value)) throw const _Invalid(MapProblem.size);
    if (!_preferences.write(key, value, canvas: canvas, fits: _fits)) return _reply(MapStatus.refused);
    save();
    return _reply(MapStatus.ready);
  }

  ExtensionReply _show(_Fields fields) {
    final text = fields.text('text').trim();
    if (text.isEmpty || text.length > _mostNotice) throw const _Invalid(MapProblem.size);
    final notice = _notice;
    if (notice == null) return _reply(MapStatus.refused);
    notice(text);
    return _reply(MapStatus.ready);
  }
}

final class _Fields {
  _Fields(this._raw, Set<String> known) {
    if (!known.containsAll(_raw.keys)) throw const _Invalid();
  }

  final Map<String, Object?> _raw;

  Object? value(String name) => _raw[name];

  String text(String name) => optionalText(name) ?? (throw const _Invalid());

  String? optionalText(String name) => switch (_raw[name]) {
    null => null,
    final String text => text,
    _ => throw const _Invalid(),
  };

  double number(String name) => switch (_raw[name]) {
    final num value when value.isFinite => value.toDouble(),
    _ => throw const _Invalid(),
  };

  bool flag(String name) => switch (_raw[name]) {
    null => false,
    final bool value => value,
    _ => throw const _Invalid(),
  };

  Map<String, Object?> map(String name) => _asMap(_raw[name]);

  List<Map<String, Object?>> maps(String name) => switch (_raw[name]) {
    null => const [],
    final List items => [for (final item in items) _asMap(item)],
    final Map items when items.isEmpty => const [],
    _ => throw const _Invalid(),
  };

  (double, double)? point(String name) {
    if (_raw[name] == null) return null;
    final fields = _Fields(map(name), const {'x', 'y'});
    return (fields.number('x'), fields.number('y'));
  }

  static Map<String, Object?> _asMap(Object? value) => switch (value) {
    final Map<String, Object?> map => map,
    final Map map when map.keys.every((key) => key is String) => map.cast(),
    _ => throw const _Invalid(),
  };
}
