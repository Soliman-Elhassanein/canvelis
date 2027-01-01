import 'dart:convert';

import 'reference_read.dart';

final _opening = RegExp(
  r'''^\s*(?:<!doctype\s+html\s*>\s*)?<html(?:\s(?:[^>"']|"[^"]*"|'[^']*')*)?>''',
  caseSensitive: false,
);
final _closing = RegExp(r'</html\s*>\s*$', caseSensitive: false);
final _structure = RegExp(r'<(?:head|body)\b[^<>]*>|</(?:head|body)\s*>', caseSensitive: false);
final _wrapper = RegExp(r'<\s*(?:!doctype\b|(?:/\s*)?html\b)', caseSensitive: false);

void _bounded(String text, int limit) {
  if (text.length > limit) throw ReferenceFailure.limit;
  final bytes = utf8.encode(text);
  if (bytes.length > limit) throw ReferenceFailure.limit;
  if (text.contains('\x00') || utf8.decode(bytes) != text) throw ReferenceFailure.denied;
}

Map<String, dynamic> _arguments(String raw) {
  _bounded(raw, 16384);
  var depth = 0;
  var members = 0;
  for (var i = 0; i < raw.length; i++) {
    final c = raw[i];
    if (c == '"') {
      while (++i < raw.length && raw[i] != '"') {
        if (raw.codeUnitAt(i) == 92) i++;
      }
    } else if (c == ':') {
      members++;
    } else if (c == '{' || c == '[') {
      if (++depth > 3) throw ReferenceFailure.denied;
    } else if (c == '}' || c == ']') {
      if (--depth < 0) throw ReferenceFailure.denied;
    }
  }
  try {
    final object = jsonDecode(raw, reviver: (key, value) {
      if (value is Map) members -= value.length;
      return value;
    });
    if (members == 0 && object is Map<String, dynamic>) return object;
  } on FormatException {
    throw ReferenceFailure.denied;
  }
  throw ReferenceFailure.denied;
}

final class VisualProposal {
  VisualProposal._(this.code);
  final String code;
}

final class VisualTransaction {
  VisualTransaction({
    required this._id,
    required this._name,
    required this._source,
    required this._current,
    required this._read,
  }) {
    _check();
    if (!RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(_id) || _name.trim().isEmpty ||
        _name.contains(RegExp(r'[\x00-\x1f/\\]|\b(?:asset|file|canvelis|data):', caseSensitive: false))) {
      throw ReferenceFailure.denied;
    }
    _bounded(_name, 255);
    _bounded(_source, 200000);
    final first = _opening.firstMatch(_source);
    final last = _closing.firstMatch(_source);
    if (first == null || last == null || first.end >= last.start) throw ReferenceFailure.denied;
    _start = first.end;
    _end = last.start;
    if (_wrapper.hasMatch(_source.substring(_start, _end))) throw ReferenceFailure.denied;
  }

  static const tools = <Map<String, Object>>[
    ...ReferenceRequest.tools,
    {
      'name': 'find_read_reference',
      'description': 'Once only. Search a case-sensitive literal and read just that text if unique. '
          'Costs two calls. Otherwise returns search results only. Use separate reads for context.',
      'parameters': ReferenceRequest.searchParameters,
    },
    {
      'name': 'propose_visual',
      'description': 'Propose 1 to 4 non-overlapping replacements together. Each before must be unique and read exactly. '
          'Use at most 512 UTF-8 bytes before and 1024 after per span. Preserve the HTML wrapper.',
      'parameters': {
        'type': 'object',
        'properties': {
          'id': {'type': 'string', 'minLength': 24, 'maxLength': 24},
          'changes': {
            'type': 'array',
            'minItems': 1,
            'maxItems': 4,
            'items': {
              'type': 'object',
              'properties': {
                'before': {'type': 'string', 'minLength': 1, 'maxLength': 512},
                'after': {'type': 'string', 'maxLength': 1024},
              },
              'required': ['before', 'after'],
              'additionalProperties': false,
            },
          },
        },
        'required': ['id', 'changes'],
        'additionalProperties': false,
      },
    },
  ];

  final String _id;
  final String _name;
  final String _source;
  final bool Function() _current;
  final Map<String, Object> Function(String, Map<String, dynamic>) _read;
  late final int _start;
  late final int _end;
  final _reads = <(int, String)>[];
  var _calls = 0;
  var _searchedExact = false;
  var _closed = false;
  var _claimed = false;
  var _published = false;
  var _repairing = false;
  Set<String>? _originals;
  VisualProposal? _proposal;
  final _changes = <(String, String)>[];

  bool get valid {
    if (_closed) return false;
    try {
      if (_current() && !_closed) return true;
    } catch (_) {
      cancel();
      return false;
    }
    cancel();
    return false;
  }

  void _check() {
    if (!valid) throw ReferenceFailure.stale;
  }

  void cancel() {
    _closed = true;
    _reads.clear();
    _proposal = null;
    _originals = null;
    _changes.clear();
  }

  List<Map<String, String>> get manifest {
    _check();
    return [{'id': _id, 'name': _name, 'type': 'visual'}];
  }

  VisualProposal? get proposal {
    _check();
    return _claimed && !_published ? null : _proposal;
  }

  List<(String, String)> get changes {
    if (_claimed && !_published) throw ReferenceFailure.stale;
    return List.of(_changes);
  }

  Map<String, Object> invoke(String operation, String rawArguments) {
    if (_claimed) throw ReferenceFailure.stale;
    return _invoke(operation, rawArguments);
  }

  bool _hasRoom(String operation) {
    final needed = switch (operation) {
      'propose_visual' => 1,
      'find_read_reference' => 3,
      _ => 2,
    };
    return _calls + needed <= 8;
  }

  Map<String, Object> _invoke(String operation, String rawArguments) {
    _check();
    try {
      if (!_hasRoom(operation)) throw ReferenceFailure.limit;
      _calls++;
      if (_proposal != null) throw ReferenceFailure.denied;
      final args = _arguments(rawArguments);
      if (args['id'] != _id) throw ReferenceFailure.denied;
      if (operation == 'propose_visual') {
        if (args.length != 2) throw ReferenceFailure.denied;
        _proposal = _build(args['changes']);
        return const {'proposed': true};
      }
      if (_repairing) throw ReferenceFailure.denied;
      if (operation == 'find_read_reference') {
        if (_searchedExact || args.length != 2 || args['query'] is! String) throw ReferenceFailure.denied;
        _searchedExact = true;
        final result = _inspect('search_reference', args);
        final offsets = result['offsets'];
        final query = args['query'] as String;
        if (offsets is! List<int>) throw ReferenceFailure.denied;
        final start = offsets.singleOrNull;
        if (start == null || overlappingVisualMatch(_source, query, start)) return result;
        _calls++;
        final read = _inspect('read_reference', {'id': _id, 'start': start, 'length': query.length});
        if (read['text'] != query) throw ReferenceFailure.stale;
        return read;
      }
      return _inspect(operation, args);
    } catch (_) {
      cancel();
      rethrow;
    }
  }

  Map<String, Object> _inspect(String operation, Map<String, dynamic> args) {
    if (operation != 'read_reference' && operation != 'search_reference') throw ReferenceFailure.denied;
    final result = _read(operation, args);
    _check();
    if (operation == 'read_reference') {
      final start = args['start'];
      final text = result['text'];
      if (start is! int || text is! String || text.length != args['length'] ||
          start < 0 || start > _source.length - text.length) {
        throw ReferenceFailure.denied;
      }
      _reads.add((start, text));
      return {'text': text};
    }
    if (result['length'] != _source.length) throw ReferenceFailure.stale;
    return result;
  }

  VisualProposal _build(Object? changes) {
    if (changes is! List || changes.isEmpty || changes.length > 4) throw ReferenceFailure.denied;
    final spans = <({int start, int end, String replacement})>[];
    final originals = <String>{};
    final replacements = <(String, String)>[];
    var replaced = 0;
    var inserted = 0;
    for (final change in changes) {
      if (change is! Map || change.length != 2) throw ReferenceFailure.denied;
      final before = change['before'];
      final after = change['after'];
      if (before is! String || after is! String || before.trim().isEmpty || before == after) {
        throw ReferenceFailure.denied;
      }
      _bounded(before, 512);
      _bounded(after, 1024);
      final start = _source.indexOf(before);
      final end = start + before.length;
      if (start < _start || end > _end || start != _source.lastIndexOf(before) ||
          !_reads.any((read) => read.$1 <= start && end <= read.$1 + read.$2.length &&
              read.$2.startsWith(before, start - read.$1))) {
        throw ReferenceFailure.denied;
      }
      replaced += before.trim().length;
      inserted += after.trim().length;
      originals.add(before);
      replacements.add((before, after));
      spans.add((start: start, end: end, replacement: after));
    }
    final original = _source.substring(_start, _end);
    final interior = original.replaceAll(_structure, '').trim().length;
    if (replaced * 2 > interior || inserted > interior) throw ReferenceFailure.denied;
    if (_repairing && (originals.length != _originals!.length || !originals.containsAll(_originals!))) {
      throw ReferenceFailure.denied;
    }
    spans.sort((a, b) => a.start.compareTo(b.start));
    final buffer = StringBuffer();
    var cursor = _start;
    for (final span in spans) {
      if (span.start < cursor) throw ReferenceFailure.denied;
      buffer..write(_source.substring(cursor, span.start))..write(span.replacement);
      cursor = span.end;
    }
    buffer.write(_source.substring(cursor, _end));
    final inner = buffer.toString();
    String structure(String text) => _structure.allMatches(text).map((tag) => tag[0]!).join();
    if (_wrapper.hasMatch(inner) || inner.trim().isEmpty || structure(inner) != structure(original)) {
      throw ReferenceFailure.denied;
    }
    final candidate = _source.substring(0, _start) + inner + _source.substring(_end);
    if (candidate == _source) throw ReferenceFailure.denied;
    _bounded(candidate, 200000);
    _originals = originals;
    _changes
      ..clear()
      ..addAll(replacements);
    return VisualProposal._(candidate);
  }

  void _review(VisualProposal reviewed) {
    _check();
    if (!identical(reviewed, _proposal)) {
      cancel();
      throw ReferenceFailure.stale;
    }
  }

  void repair(VisualProposal rejected) {
    if (_claimed) throw ReferenceFailure.stale;
    _repair(rejected);
  }

  void _repair(VisualProposal rejected) {
    _review(rejected);
    if (_repairing || _calls >= 8) {
      cancel();
      throw ReferenceFailure.limit;
    }
    _repairing = true;
    _proposal = null;
    _changes.clear();
  }

  String confirm(VisualProposal reviewed) {
    if (_claimed && !_published) throw ReferenceFailure.stale;
    _review(reviewed);
    cancel();
    return reviewed.code;
  }
}

final class VisualEdit {
  VisualEdit(this._transaction) {
    _transaction._check();
    if (_transaction._claimed || _transaction._calls != 0) throw ReferenceFailure.stale;
    _transaction._claimed = true;
  }

  final VisualTransaction _transaction;

  bool offers(String operation) =>
      _transaction._hasRoom(operation) && (operation != 'find_read_reference' || !_transaction._searchedExact);

  bool get exhausted => _transaction._calls >= 8;
  bool get valid => !_transaction._published && _transaction.valid;
  List<Map<String, String>> get manifest => _transaction.manifest;

  VisualProposal? get proposal {
    if (!valid) throw ReferenceFailure.stale;
    return _transaction._proposal;
  }

  Map<String, Object> invoke(String operation, String arguments) {
    if (!valid) throw ReferenceFailure.stale;
    return _transaction._invoke(operation, arguments);
  }

  void repair(VisualProposal rejected) {
    if (!valid) throw ReferenceFailure.stale;
    _transaction._repair(rejected);
  }

  void publish(VisualProposal reviewed) {
    if (!valid) throw ReferenceFailure.stale;
    _transaction._review(reviewed);
    _transaction._published = true;
  }

  void cancel() {
    if (!_transaction._published) _transaction.cancel();
  }
}
