import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../canvas/adapters/failure_log.dart';

class CanvasStatusBar {
  static const _channel = MethodChannel('canvelis/status_bar');

  final supported = !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS);
  bool _enabled = false;
  bool _keyboard = false;
  bool _landscape = false;
  Timer? _afterKeyboard;

  bool get enabled => _enabled;

  void setEnabled(bool value) {
    if (!supported || _enabled == value) return;
    _enabled = value;
    _afterKeyboard?.cancel();
    unawaited(_apply());
  }

  void resume() {
    if (_enabled) unawaited(_apply());
  }

  void follow({required bool landscape, required bool keyboard}) {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final rotated = landscape != _landscape;
    final dismissed = _keyboard && !keyboard;
    _landscape = landscape;
    _keyboard = keyboard;
    if (!_enabled) return;
    if (keyboard) {
      _afterKeyboard?.cancel();
    } else if (dismissed) {
      _afterKeyboard = Timer(const Duration(milliseconds: 1100), resume);
    } else if (rotated) {
      resume();
    }
  }

  Future<void> _apply() async {
    try {
      await _channel.invokeMethod<void>('setFocusMode', _enabled);
    } catch (error, stack) {
      logFailure('Changing canvas status bar visibility failed', error, stack);
    }
  }

  void dispose() => setEnabled(false);
}
