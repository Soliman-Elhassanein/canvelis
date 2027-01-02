import 'dart:convert';

import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/local_store_web.dart' if (dart.library.io) 'settings_io.dart' as platform;
import '../keyboard_shortcuts.dart';
import 'contract.dart';
import 'json_size.dart';

const _format = 1;
const _mostKeys = 64;
const _mostCanvases = 256;
const _mostText = 4096;
const _preferenceLimit = 256 * 1024;

final class PreferenceTable {
  PreferenceTable([Map<String, Object>? values, Map<String, Map<String, Object>>? canvases])
    : _values = values ?? {},
      _canvases = canvases ?? {};

  final Map<String, Object> _values;
  final Map<String, Map<String, Object>> _canvases;

  late int _bytes = jsonBytes(toJson());
  int get bytes => _bytes;

  static bool keeps(Object? value) =>
      value == null || value is bool || value is num && value.isFinite || value is String && value.length <= _mostText;

  static bool names(String key) => key.isNotEmpty && key.length <= 64;

  Object? read(String key, {String? canvas}) => (canvas == null ? _values : _canvases[canvas])?[key];

  bool write(String key, Object? value, {String? canvas, bool Function(int)? fits}) {
    if (!names(key) || !keeps(value)) return false;
    final held = canvas == null ? _values : _canvases[canvas] ?? {};
    final old = held[key];
    if (old == null && value == null) return true;
    if (old == null && held.length >= _mostKeys) return false;
    final otherKeys = held.length - (old == null ? 0 : 1);
    int field(Object? item) => item == null ? 0 : jsonBytes(key) + 1 + jsonBytes(item) + (otherKeys > 0 ? 1 : 0);
    var growth = field(value) - field(old);
    if (canvas != null && otherKeys == 0) {
      if (!_canvases.containsKey(canvas)) {
        growth += jsonBytes(canvas) + 3 + (_canvases.isEmpty ? 0 : 1);
      } else if (value == null) {
        growth -= jsonBytes(canvas) + 3 + (_canvases.length > 1 ? 1 : 0);
      }
    }
    final evict = canvas != null && !_canvases.containsKey(canvas) && _canvases.length >= _mostCanvases;
    if (evict) {
      final first = _canvases.keys.first;
      growth -= jsonBytes(first) + 2 + jsonBytes(_canvases[first]);
    }
    final next = _bytes + growth;
    if (growth > 0 && (next > _preferenceLimit || fits?.call(growth) == false)) return false;
    if (value == null) {
      held.remove(key);
    } else {
      held[key] = value;
    }
    if (canvas != null) {
      _canvases.remove(canvas);
      if (evict) _canvases.remove(_canvases.keys.first);
      if (held.isNotEmpty) _canvases[canvas] = held;
    }
    _bytes = next;
    return true;
  }

  Map<String, Object?> toJson() => {'package': _values, 'canvases': _canvases};

  static Map<String, Object> _table(Object? raw) => {
    if (raw is Map)
      for (final MapEntry(:key, :value) in raw.entries)
        if (key is String && value != null && names(key) && keeps(value)) key: value as Object,
  };

  factory PreferenceTable.fromJson(Object? raw) => raw is! Map
      ? PreferenceTable()
      : PreferenceTable(_table(raw['package']), {
          if (raw['canvases'] case final Map canvases)
            for (final MapEntry(:key, :value) in canvases.entries)
              if (key is String) key: _table(value),
        });
}

final class ExtensionRecord {
  ExtensionRecord({
    required this.id,
    required this.folder,
    required this.name,
    required this.version,
    required this.digest,
    required this.requested,
    this.enabled = false,
    Set<ExtensionPermission>? granted,
    Set<ExtensionPermission>? denied,
    Map<String, StoredKey?>? shortcuts,
    PreferenceTable? preferences,
  }) : granted = granted ?? {},
       denied = denied ?? {},
       shortcuts = shortcuts ?? {},
       preferences = preferences ?? PreferenceTable();

  final String id;
  final String folder;
  String name;
  String version;
  String digest;
  Set<ExtensionPermission> requested;
  bool enabled;
  final Set<ExtensionPermission> granted;
  final Set<ExtensionPermission> denied;
  final Map<String, StoredKey?> shortcuts;
  final PreferenceTable preferences;

  bool adopt(ExtensionManifest manifest, bool Function(int) fits) {
    final permissions = jsonBytes(_ids(manifest.permissions)) - jsonBytes(_ids(requested));
    final metadata = jsonBytes(manifest.name) - jsonBytes(name) +
        jsonBytes(manifest.version) - jsonBytes(version) +
        jsonBytes(manifest.digest) - jsonBytes(digest) + permissions;
    if ((metadata > 0 || permissions > 0) && !fits(metadata + permissions)) return false;
    name = manifest.name;
    version = manifest.version;
    digest = manifest.digest;
    requested = manifest.permissions;
    granted
      ..retainAll(requested)
      ..removeAll(denied);
    denied.retainAll(requested);
    return true;
  }

  static List<String> _ids(Iterable<ExtensionPermission> permissions) => [for (final item in permissions) item.id];

  Map<String, Object?> toJson({bool includePreferences = true, bool compact = false}) => {
    'id': id,
    'folder': folder,
    'name': name,
    'version': version,
    'digest': digest,
    'requested': _ids(requested),
    if (!compact || enabled) 'enabled': enabled,
    if (!compact || granted.isNotEmpty) 'granted': _ids(granted),
    'denied': _ids(denied),
    'shortcuts': {for (final MapEntry(:key, :value) in shortcuts.entries) key: value?.toJson()},
    'preferences': includePreferences ? preferences.toJson() : null,
  };

  int get controlReserve =>
      (enabled ? 1 : 0) + jsonBytes(_ids(requested)) + jsonBytes(const []) -
      jsonBytes(_ids(granted)) - jsonBytes(_ids(denied));

  static ExtensionRecord? fromJson(Object? raw) {
    if (raw
        case {
          'id': final String id,
          'folder': final String folder,
          'name': final String name,
          'version': final String version,
          'digest': final String digest,
        } when id.isNotEmpty && folder.isNotEmpty) {
      Set<ExtensionPermission> permissions(String field) => {
        if (raw[field] case final List items)
          for (final item in items)
            if (item is String) ?ExtensionPermission.of(item),
      };
      final requested = permissions('requested');
      return ExtensionRecord(
        id: id,
        folder: folder,
        name: name,
        version: version,
        digest: digest,
        requested: requested,
        enabled: raw['enabled'] == true,
        granted: permissions('granted').intersection(requested),
        denied: permissions('denied').intersection(requested),
        shortcuts: {
          if (raw['shortcuts'] case final Map keys)
            for (final MapEntry(:key, :value) in keys.entries)
              if (key is String) key: StoredKey.fromJson(value),
        },
        preferences: PreferenceTable.fromJson(raw['preferences']),
      );
    }
    return null;
  }
}

typedef ExtensionChoiceMade = ({String owner, Set<String> asked});

final class ExtensionState {
  ExtensionState({List<ExtensionRecord>? records, Map<String, ExtensionChoiceMade>? choices})
    : records = records ?? [],
      choices = choices ?? {};

  final List<ExtensionRecord> records;
  final Map<String, ExtensionChoiceMade> choices;

  void forget(String id) {
    records.removeWhere((record) => record.id == id);
    choices.removeWhere((_, made) => made.owner == id);
    choices.updateAll((_, made) => (owner: made.owner, asked: made.asked.difference({id})));
  }

  bool fits(int growth) {
    var remaining = extensionFileLimit - growth;
    for (final record in records) {
      remaining -= record.preferences.bytes - jsonBytes(null) + record.controlReserve;
      if (remaining < 0) return false;
    }
    return jsonBytes(toJson(includePreferences: false), limit: remaining) <= remaining;
  }

  Map<String, Object?> toJson({bool includePreferences = true, bool compact = false}) => {
    'format': _format,
    'packages': [
      for (final record in records) record.toJson(includePreferences: includePreferences, compact: compact),
    ],
    'choices': {
      for (final MapEntry(:key, :value) in choices.entries)
        key: {'owner': value.owner, 'asked': [...value.asked]},
    },
  };

  factory ExtensionState.fromJson(Map raw) {
    final seen = <String>{};
    return ExtensionState(
      records: [
        if (raw['packages'] case final List packages)
          for (final item in packages)
            if (ExtensionRecord.fromJson(item) case final record? when seen.add(record.id)) record,
      ],
      choices: {
        if (raw['choices'] case final Map choices)
          for (final MapEntry(:key, :value) in choices.entries)
            if ((key, value) case (final String slot, {'owner': final String owner, 'asked': final List asked}))
              slot: (owner: owner, asked: asked.whereType<String>().toSet()),
      },
    );
  }
}

class ExtensionStore {
  ExtensionStore({String? directory}) : _directory = directory ?? platform.dataDirectory();

  final String? _directory;
  bool _writable = true;
  bool get writable => _writable;
  ExtensionState? _pending;
  Future<bool>? _writing;

  String? get _path => _directory == null ? null : '$_directory/extensions.json';

  Future<ExtensionState> load() async {
    final path = _path;
    if (path == null) return ExtensionState();
    try {
      final bytes = await platform.readFile(path);
      if (bytes == null) return ExtensionState();
      Object? raw;
      try {
        raw = jsonDecode(utf8.decode(bytes));
      } on FormatException catch (error, stack) {
        logFailure('Reading extensions failed; the file was kept aside', error, stack);
      }
      if (raw case {'format': final int format}) {
        if (format == _format) return ExtensionState.fromJson(raw as Map);
        _writable = false;
        logFailure('The extensions file was made by a newer version and was left unchanged');
        return ExtensionState();
      }
      await platform.moveCorruptAside(path);
    } catch (error, stack) {
      _writable = false;
      logFailure('Reading extensions failed; the file was left unchanged', error, stack);
    }
    return ExtensionState();
  }

  Future<bool> save(ExtensionState state) {
    final path = _path;
    if (path == null || !_writable) return Future.value(false);
    _pending = state;
    return _writing ??= _writeLatest(path);
  }

  Future<bool> _write(String path, ExtensionState state) async {
    var snapshot = state.toJson();
    if (jsonBytes(snapshot, limit: extensionFileLimit) > extensionFileLimit) {
      snapshot = state.toJson(compact: true);
      if (jsonBytes(snapshot, limit: extensionFileLimit) > extensionFileLimit) return false;
    }
    await platform.writeFile(path, utf8.encode(jsonEncode(snapshot)));
    return true;
  }

  Future<bool> _writeLatest(String path) async {
    var saved = false;
    try {
      while (_pending != null) {
        final state = _pending!;
        _pending = null;
        try {
          saved = await _write(path, state);
        } catch (error, stack) {
          logFailure('Saving extensions failed', error, stack);
          saved = false;
        }
      }
      return saved;
    } finally {
      _writing = null;
    }
  }
}
