import 'dart:developer' show log;

import 'package:flutter/foundation.dart';

import 'browser_excerpt.dart';

const quietMedia = '''
(() => {
  const quiet = (event) => event.target.pause();
  addEventListener('play', quiet, true);
  for (const press of ['pointerdown', 'keydown']) {
    addEventListener(press, () => removeEventListener('play', quiet, true), {capture: true, once: true});
  }
  for (const media of document.querySelectorAll('video, audio')) media.pause();
})()''';

enum WebTrouble { unreachable, crashed, cannotStart, unsafe }

abstract class WebPage extends ChangeNotifier {
  WebPage(this._address);

  String _address;
  bool _loading = true;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _microphoneOn = false;
  bool _disposed = false;
  WebTrouble? _trouble;
  void Function(bool allowed)? _answer;

  String? _current;
  String get currentAddress => _current ?? _address;

  @protected
  void requested(String address) {
    _current ??= _address;
    _address = address;
    follow(loading: true);
  }

  String get address => _address;
  bool get loading => _loading;
  bool get canGoBack => _canGoBack;
  bool get canGoForward => _canGoForward;
  bool get microphoneOn => _microphoneOn;
  bool get asking => _answer != null;
  bool get choosingFiles => false;
  bool get disposed => _disposed;
  WebTrouble? get trouble => _trouble;

  VoidCallback? onSelectionAction;

  BrowserExcerpt? takeVerifiedSelection() => null;

  void go(String address);
  void back();
  void forward();
  void reload();
  void stop();
  void show(bool visible);
  void rest();
  void wake();

  int _intent = 0;
  Future<void> _media = Future.value();

  @protected
  void changePlayback(Future<void> Function() apply, {Future<void> Function()? quiet}) {
    final intent = ++_intent;
    _media = _media.then((_) async {
      if (disposed) return;
      if (quiet != null) {
        if (intent != _intent) return;
        try {
          await quiet();
        } catch (error, stack) {
          log('Quieting a website failed', error: error, stackTrace: stack);
        }
        if (disposed || intent != _intent) return;
      }
      await apply();
    }).catchError((Object error, StackTrace stack) {
      log('Changing website playback failed', error: error, stackTrace: stack);
    });
  }

  bool mayListen({required bool allowed}) => allowed;

  Future<Uint8List?> systemPicture() async => null;

  void answer({required bool allow}) {
    final answer = _answer;
    if (answer == null) return;
    _answer = null;
    answer(allow);
    changed();
  }

  @protected
  void follow({String? address, bool? loading, bool? canGoBack, bool? canGoForward, bool? microphoneOn}) {
    if (address != null) _current = _address = address;
    _loading = loading ?? _loading;
    _canGoBack = canGoBack ?? _canGoBack;
    _canGoForward = canGoForward ?? _canGoForward;
    _microphoneOn = microphoneOn ?? _microphoneOn;
    changed();
  }

  @protected
  void started() {
    _trouble = null;
    _loading = true;
    _answer?.call(false);
    _answer = null;
    changed();
  }

  @protected
  void fail(WebTrouble trouble) {
    _trouble = trouble;
    _loading = false;
    changed();
  }

  @protected
  void ask(void Function(bool allowed) answer) {
    if (_answer != null || _disposed) {
      answer(false);
      return;
    }
    _answer = answer;
    changed();
  }

  @protected
  void changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _answer?.call(false);
    _answer = null;
    super.dispose();
  }
}
