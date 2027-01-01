import 'dart:async';

import 'ports.dart';

class Autosave {
  Autosave(this._store, {this._supported = true, this.onFailure});

  static const delay = Duration(seconds: 1);
  static const longestWait = Duration(seconds: 10);

  final CanvasStore _store;
  final bool _supported;
  final void Function(Object error, StackTrace stack)? onFailure;
  bool Function()? beforeSave;
  void Function()? saveLater;
  Timer? _timer;
  Timer? _latest;
  bool _dirty = false;
  Future<bool>? _saving;

  bool get dirty => _dirty;

  void edited() {
    if (!_supported) return;
    _dirty = true;
    _timer?.cancel();
    _timer = Timer(delay, _saveSoon);
  }

  void typed() {
    edited();
    if (!_supported) return;
    _latest ??= Timer(longestWait, () {
      _latest = null;
      _saveSoon();
    });
  }

  void _saveSoon() {
    if (_saving != null) return edited();
    saveLater == null ? _save() : saveLater!();
  }

  Future<void> saveNow() async {
    if (_dirty) await _save();
  }

  Future<void> flush() async {
    do {
      _timer?.cancel();
    } while ((_dirty || _saving != null) && await _save());
  }

  Future<bool> _save() => _saving ??= _run().whenComplete(() => _saving = null);

  Future<bool> _run() async {
    _dirty = false;
    _latest?.cancel();
    _latest = null;
    try {
      if (beforeSave?.call() == false) {
        _dirty = true;
        return false;
      }
      await _store.save();
      return true;
    } catch (error, stack) {
      _dirty = true;
      onFailure?.call(error, stack);
      return false;
    }
  }
}
