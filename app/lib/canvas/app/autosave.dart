import 'dart:async';

import 'ports.dart';

/// Saves the canvas a second after the last edit, one save at a time. Edits that land
/// while a save is running go into the next save; a failed save stays dirty and is
/// retried on the next edit.
class Autosave {
  Autosave(this._store, {this._supported = true, this.onFailure});

  static const delay = Duration(seconds: 1);

  final CanvasStore _store;
  final bool _supported;
  final void Function(Object error)? onFailure;
  Timer? _timer;
  bool _dirty = false;
  Future<void>? _saving;

  bool get dirty => _dirty;

  /// A completed edit or view change happened.
  void edited() {
    if (!_supported) return;
    _dirty = true;
    _timer?.cancel();
    _timer = Timer(delay, () {
      _timer = null;
      _save();
    });
  }

  /// Saves pending edits now, before the app goes away.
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
        await _store.save();
      } catch (error) {
        _dirty = true;
        onFailure?.call(error);
        return;
      }
    }
  }
}
