import 'dart:convert';
import 'dart:math';

import '../canvas/adapters/rust_engine.dart';
import '../src/rust/api.dart' show EmbedKind;

enum ReferenceFailure { stale, denied, limit }

typedef _Snapshot = ({String text, int stamp, int versions});

final _token = RegExp(r'''[^\s<>"'\x60=()\[\]{}]+''');
final _division = RegExp(r'^\d+(?:\.\d+)?/(?:\d+(?:\.\d+)?|[A-Za-z_]\w*)[;,]?$');
final _closing = RegExp(r'^/[A-Za-z][A-Za-z0-9-]*$');

final _location = RegExp(
  r'''\b(?:asset|file|canvelis|data):|(?:[a-z]:|~)?[/\\]''',
  caseSensitive: false,
);
final _pathBoundary = RegExp(r'''[\s<>“‘"'\x60=(:;,\[{}]''');
final _pathContinuation = RegExp(r'/[\w.-]+/');
final _unquotedEnd = RegExp(r'''[\s<>"\x60]''');

const _quotes = <String, Pattern>{'"': '"', "'": "'", '\x60': '\x60', '“': '”', '‘': '’'};

bool _closingTag(String text, EmbedKind kind, int start, int end) =>
    kind == EmbedKind.visual &&
    start > 0 &&
    text[start - 1] == '<' &&
    end < text.length &&
    text[end] == '>' &&
    _closing.hasMatch(text.substring(start, end));

String _maskLocations(String text, EmbedKind kind, Set<int> divisions) {
  final out = StringBuffer();
  var from = 0;
  for (final match in _location.allMatches(text)) {
    if (match.start < from || divisions.contains(match.start)) continue;
    final before = match.start == 0 ? '' : text[match.start - 1];
    if (match.end == match.start + 1 &&
        before.isNotEmpty &&
        !_pathBoundary.hasMatch(before) &&
        _pathContinuation.matchAsPrefix(text, match.start) == null) {
      continue;
    }
    final stop = text.indexOf(_quotes[before] ?? _unquotedEnd, match.end);
    final end = stop < 0 ? text.length : stop;
    if (_closingTag(text, kind, match.start, end)) continue;
    out
      ..write(text.substring(from, match.start))
      ..write(' ' * (end - match.start));
    from = end;
  }
  if (from == 0) return text;
  return (out..write(text.substring(from))).toString();
}

final _scriptTag = RegExp(r'<script(?=[\s>])[^<>]*>|</script\s*>', caseSensitive: false);
final _expression = RegExp(
  r'''"(?:\\.|[^"\\])*(?:"|$)|'(?:\\.|[^'\\])*(?:'|$)|\x60(?:\\.|[^\x60\\])*(?:\x60|$)|'''
  r'''//[^\r\n]*|/\*[\s\S]*?(?:\*/|$)|\b\w+(?:\s+(?=/\s))?(/)(?=\s*\w+(?:/\d+)?(?:[\s;,)<}\]]|$))''',
);

Set<int> _divisions(String text) {
  final offsets = <int>{};
  int? start;
  for (final tag in _scriptTag.allMatches(text)) {
    if (!tag[0]!.startsWith('</')) {
      start ??= tag.end;
    } else if (start != null) {
      for (final match in _expression.allMatches(text.substring(start, tag.start))) {
        if (match[1] != null) offsets.add(start + match.end - 1);
      }
      start = null;
    }
  }
  return offsets;
}

String _mask(String source, EmbedKind kind) {
  final divisions = kind == EmbedKind.visual ? _divisions(source) : const <int>{};
  final text = _maskLocations(source, kind, divisions);
  return text.replaceAllMapped(_token, (match) {
    final word = match[0]!;
    if (!word.contains(r'\')) {
      if (!word.contains('/') || _division.hasMatch(word)) return word;
      if ('/'.allMatches(word).every((slash) => divisions.contains(match.start + slash.start))) return word;
      if (_closingTag(text, kind, match.start, match.end)) return word;
    }
    return ' ' * word.length;
  });
}

bool overlappingVisualMatch(String source, String query, int start) {
  for (var shift = 1; shift < query.length; shift++) {
    if (query.startsWith(query.substring(shift))) {
      return _mask(source, EmbedKind.visual).lastIndexOf(query) != start;
    }
  }
  return false;
}

bool sensitiveSelection(String text) => _mask(text, EmbedKind.text) != text;

String sharedMapHeading(String text) => _mask(text, EmbedKind.mindMap);

bool _boundary(String text, int index) =>
    index == text.length || (text.codeUnitAt(index) & 0xfc00) != 0xdc00;

final class NamedReference {
  NamedReference._(this._engine, this._id, this._name, this._kind, this._current);

  final RustEngine _engine;
  final int _id;
  final String _name;
  final EmbedKind _kind;
  final bool Function() _current;
  late final _Snapshot _original;
  late final String _scope;
  bool _revoked = false;

  bool get current => !_revoked && _current();

  EmbedKind get kind => _kind;

  String get name => _name;

  void revoke() => _revoked = true;

  factory NamedReference.capture(
    RustEngine engine,
    int id,
    String name, {
    required bool Function() current,
    int start = 0,
    int? end,
  }) {
    if (!current()) throw ReferenceFailure.stale;
    if (name.length > 255 ||
        name.trim().isEmpty ||
        name.contains(RegExp(r'[\x00-\x1f]')) ||
        _location.hasMatch(name)) {
      throw ReferenceFailure.denied;
    }
    final item = engine.listEmbeds().where((e) => e.id == id).singleOrNull;
    if (item == null || item.name != name || item.damaged) throw ReferenceFailure.stale;
    final ref = NamedReference._(engine, id, name, item.kind, current);
    final snapshot = ref._snapshot();
    ref._original = snapshot;
    final text = snapshot.text;
    final stop = end ?? text.length;
    if (start < 0 || start >= stop || stop > text.length || !_boundary(text, start) || !_boundary(text, stop)) {
      throw ReferenceFailure.denied;
    }
    ref._scope = _mask(text, item.kind).substring(start, stop);
    if (ref._scope.trim().isEmpty) throw ReferenceFailure.denied;
    return ref;
  }

  _Snapshot _snapshot() {
    switch (_kind) {
      case EmbedKind.visual:
        final value = _engine.visual(_id);
        if (value != null) return (text: value.$1, stamp: value.$2, versions: value.$3);
      case EmbedKind.text:
        final value = _engine.textEmbed(_id);
        if (value != null) return (text: value.text, stamp: value.stamp, versions: 0);
      case EmbedKind.page:
        final value = _engine.typedPage(_id);
        if (value != null) return (text: value.text, stamp: value.stamp, versions: 0);
      default:
        throw ReferenceFailure.denied;
    }
    throw ReferenceFailure.stale;
  }
}

final class ReferenceRequest {
  ReferenceRequest(Iterable<NamedReference> selected, {required this._active}) {
    final random = Random.secure();
    final seen = <int>{};
    for (final ref in selected) {
      if (_refs.length == 8) throw ReferenceFailure.limit;
      if (!seen.add(ref._id)) throw ReferenceFailure.denied;
      final token = base64Url.encode(List.generate(18, (_) => random.nextInt(256)));
      _refs[token] = ref;
    }
    _check();
  }

  final bool Function() _active;
  final _refs = <String, NamedReference>{};
  final _disclosed = <String, Set<int>>{};
  int _remaining = 4096;
  var _calls = 0;

  void cancel() {
    _refs.clear();
    _disclosed.clear();
  }

  void _charge(String id, String source, List<int> offsets, int length) {
    final cost = offsets.length * length;
    if (cost > _remaining) throw ReferenceFailure.limit;
    final positions = _disclosed.putIfAbsent(id, () => <int>{});
    final added = <int>{};
    for (final start in offsets) {
      for (var i = start; i < start + length; i++) {
        if (!positions.contains(i)) added.add(i);
      }
    }
    if (positions.length + added.length >= source.trim().length) throw ReferenceFailure.limit;
    positions.addAll(added);
    _remaining -= cost;
  }

  bool get valid {
    if (_refs.isEmpty) return false;
    try {
      if (_fresh() && _refs.isNotEmpty) return true;
    } catch (_) {
      cancel();
      return false;
    }
    cancel();
    return false;
  }

  bool _fresh() {
    if (!_active() || !_refs.values.every((ref) => ref.current)) return false;
    final engine = _refs.values.first._engine;
    final items = engine.listEmbeds();
    for (final ref in _refs.values) {
      final item = items.where((e) => e.id == ref._id).singleOrNull;
      if (!identical(engine, ref._engine) ||
          item == null ||
          item.damaged ||
          item.name != ref._name ||
          item.kind != ref._kind ||
          ref._snapshot() != ref._original) {
        return false;
      }
    }
    return true;
  }

  void _check() {
    if (!valid) throw ReferenceFailure.stale;
  }

  List<Map<String, String>> get manifest {
    _check();
    return [
      for (final entry in _refs.entries)
        {'id': entry.key, 'name': entry.value._name, 'type': entry.value._kind.name},
    ];
  }

  static const searchParameters = {
    'type': 'object',
    'properties': {
      'id': {'type': 'string'},
      'query': {'type': 'string', 'minLength': 1, 'maxLength': 128},
    },
    'required': ['id', 'query'],
    'additionalProperties': false,
  };

  static const tools = <Map<String, Object>>[
    {
      'name': 'search_reference',
      'description': 'Find a case-sensitive literal. Returns up to eight UTF-16 offsets and scope length.',
      'parameters': searchParameters,
    },
    {
      'name': 'read_reference',
      'description': 'Read only the needed fragment in UTF-16 units. Never request an entire document.',
      'parameters': {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
          'start': {'type': 'integer', 'minimum': 0},
          'length': {'type': 'integer', 'minimum': 1, 'maximum': 512},
        },
        'required': ['id', 'start', 'length'],
        'additionalProperties': false,
      },
    },
  ];

  Map<String, Object> invoke(String operation, Map<String, dynamic> arguments) {
    if (_calls >= 8) throw ReferenceFailure.limit;
    _check();
    _calls++;
    final id = arguments['id'];
    if (id is! String || id.length != 24) throw ReferenceFailure.denied;
    final ref = _refs[id];
    if (ref == null) throw ReferenceFailure.denied;
    final source = ref._scope;
    if (operation == 'search_reference' && arguments.length == 2) {
      final query = arguments['query'];
      if (query is! String || query.length > 128 || query.trim().isEmpty || utf8.decode(utf8.encode(query)) != query) {
        throw ReferenceFailure.denied;
      }
      final offsets = query.allMatches(source).take(8).map((m) => m.start).toList();
      _charge(id, source, offsets, query.length);
      return {'offsets': offsets, 'length': source.length};
    }
    if (operation != 'read_reference' || arguments.length != 3) throw ReferenceFailure.denied;
    final start = arguments['start'];
    final length = arguments['length'];
    if (start is! int ||
        length is! int ||
        length < 1 ||
        length > 512 ||
        start < 0 ||
        start > source.length - length ||
        !_boundary(source, start) ||
        !_boundary(source, start + length)) {
      throw ReferenceFailure.denied;
    }
    _charge(id, source, [start], length);
    return {'text': source.substring(start, start + length)};
  }
}
