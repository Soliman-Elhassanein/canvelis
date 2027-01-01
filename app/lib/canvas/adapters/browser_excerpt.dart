import 'package:flutter/foundation.dart';

final class BrowserExcerpt {
  BrowserExcerpt(this.text, this._current, this._release);

  final String text;
  final bool Function() _current;
  VoidCallback? _release;

  bool get valid {
    if (_release == null) return false;
    if (text.length <= 4096 && text.trim().isNotEmpty && _current()) return true;
    dispose();
    return false;
  }

  void dispose() {
    final release = _release;
    _release = null;
    release?.call();
  }
}
