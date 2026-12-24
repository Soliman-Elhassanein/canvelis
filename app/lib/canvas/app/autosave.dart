import 'dart:async';

import 'ports.dart';

class Autosave {
  Autosave(this._store, {this._supported = true, this.onFailure});

  static const delay = Duration(seconds: 1);

  final CanvasStore _store;
  final bool _supported;
  final void Function(Object error, StackTrace stack)? onFailure;
  Future<void> Function()? beforeSave;
  Timer? _timer;
  bool _dirty = false;
  Future<void>? _saving;

  bool get dirty => _dirty;

  void edited() {
    if (!_supported) return;
    _dirty = true;
    _timer?.cancel();
    _timer = Timer(delay, () {
      _timer = null;
      _save();
    });
  }

  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    if (!_supported) return Future.value();
    return _save();
  }

  Future<void> _save() {
    final active = _saving;
    if (active != null) return active;
    if (!_dirty) return Future.value();
    final running = _run().whenComplete(() => _saving = null);
    _saving = running;
    return running;
  }

  Future<void> _run() async {
    while (_dirty) {
      _dirty = false;
      try {
        if (beforeSave case final prepare?) await prepare();
        await _store.save();
      } catch (error, stack) {
        _dirty = true;
        onFailure?.call(error, stack);
        return;
      }
    }
  }
}
