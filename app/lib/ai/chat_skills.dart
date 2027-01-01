import 'package:flutter/foundation.dart';

import '../canvas/adapters/failure_log.dart';

enum SkillWrite { invalid, conflict, unconfirmed, saved }

class ChatSkillLibrary {
  ChatSkillLibrary({Map<String, String> initial = const {}, this._write}) : _items = Map.unmodifiable(initial);

  final Future<void> Function(Map<String, String>)? _write;
  Map<String, String> _items;
  Map<String, String> get items => _items;
  final _identities = <String, Object>{};
  final _changes = ValueNotifier(0);

  Future<SkillWrite> _persist() async {
    final save = _write;
    if (save == null) return SkillWrite.unconfirmed;
    try {
      await save(_items);
      return SkillWrite.saved;
    } catch (error, stack) {
      logFailure('Saving assistant skills failed', error, stack);
      return SkillWrite.unconfirmed;
    }
  }
}

class ChatSkills {
  ChatSkills(this._library);

  final ChatSkillLibrary _library;
  String? _active;
  Object? _identity;

  Map<String, String> get items => _library.items;
  String? get selected => _identity != null && _library._identities[_active] == _identity ? _active : null;
  String? get instructions => items[selected];
  Object? get selection => selected == null ? null : _identity;
  Listenable get changes => _library._changes;

  bool select(String name) {
    if (!items.containsKey(name)) return false;
    if (selected == name) return true;
    _active = name;
    _identity = _library._identities[name] ??= Object();
    _library._changes.value++;
    return true;
  }

  void clear() {
    _active = null;
    _identity = null;
    _library._changes.value++;
  }

  Map<String, String>? _pending;

  Future<SkillWrite> retry() async {
    final pending = _pending;
    if (pending == null) return SkillWrite.unconfirmed;
    if (!identical(pending, items)) return SkillWrite.conflict;
    final result = await _library._persist();
    if (result == SkillWrite.saved && identical(pending, _pending)) _pending = null;
    return result;
  }

  Future<SkillWrite> save(String name, String instructions, {String? replacing}) async {
    final title = name.trim();
    final text = instructions.trim();
    if (title.isEmpty || text.isEmpty || replacing != null && !items.containsKey(replacing)) {
      return SkillWrite.invalid;
    }
    if (items.keys.any((key) => key != replacing && key.toLowerCase() == title.toLowerCase())) {
      return SkillWrite.invalid;
    }
    final follow = replacing != null && selected == replacing;
    _library._items = Map.unmodifiable({
      for (final entry in items.entries)
        if (entry.key == replacing) title: text else entry.key: entry.value,
      if (replacing == null) title: text,
    });
    if (replacing != null) _library._identities.remove(replacing);
    if (follow) {
      select(title);
    } else if (replacing != null) {
      _library._changes.value++;
    }
    _pending = items;
    return retry();
  }

  Future<SkillWrite> delete(String name) async {
    if (!items.containsKey(name)) return SkillWrite.invalid;
    _library._items = Map.unmodifiable(Map.of(items)..remove(name));
    _library._identities.remove(name);
    if (_active == name) {
      clear();
    } else {
      _library._changes.value++;
    }
    _pending = items;
    return retry();
  }
}
