import 'dart:async';
import 'dart:convert';
import 'dart:developer' show log;

import 'package:flutter/foundation.dart';

import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

const includesBlocking = !bool.fromEnvironment('GOOGLE_PLAY');
bool get supportsBlocking => includesBlocking && !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.linux || defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.windows);

final webBlocking = WebBlocking();

class WebBlocking extends ChangeNotifier {
  int _mask = 0;
  final _paused = <String>{};
  String? _file;
  Future<void> _writes = Future.value();

  bool get enabled => _mask != 0;
  bool allows(String host) => _paused.contains(host);
  bool selected(int bit) => _mask & bit != 0;
  Map<String, Object> get configuration => {'mask': _mask, 'paused': _paused.toList()};

  Future<void> load(String directory) async {
    _file = '$directory/website-blocking.json';
    try {
      final bytes = await platform.readFile(_file!);
      if (bytes == null) return;
      final value = jsonDecode(utf8.decode(bytes));
      if (value case {'mask': int mask, 'paused': List hosts} when mask >= 0 && mask <= 7) {
        _mask = mask;
        _paused.addAll(hosts.whereType<String>());
      }
    } on Exception catch (error) {
      log('Reading website settings failed', error: error);
    }
  }

  void toggle(int bit) {
    _mask ^= bit;
    _save();
  }

  void toggleHost(String host) {
    if (!_paused.remove(host)) _paused.add(host);
    _save();
  }

  Future<void> get saved => _writes;

  void _save() {
    notifyListeners();
    final file = _file;
    if (file == null) return;
    final bytes = utf8.encode(jsonEncode(configuration));
    _writes = _writes.then((_) => platform.writeFile(file, bytes)).catchError((Object error) {
      log('Saving website settings failed', error: error);
    });
  }
}

class PageBlocking {
  PageBlocking(this._apply, this._host, this._reload);

  final Future<void> Function(int, List<String>) _apply;
  final String Function() _host;
  final void Function() _reload;
  int _mask = 0;
  List<String> _paused = [];
  bool _closed = false;
  bool _updating = false;
  bool _changed = false;

  Future<void> start() async {
    webBlocking.addListener(_update);
    if (webBlocking.enabled) await _update(initial: true);
  }

  Future<void> _update({bool initial = false}) async {
    _changed = true;
    if (_updating) return;
    _updating = true;
    final oldMask = _mask;
    final oldPaused = _paused;
    try {
      while (_changed && !_closed) {
        _changed = false;
        final mask = webBlocking._mask;
        final paused = webBlocking._paused.toList();
        if (mask != 0 || _mask != 0) await _apply(mask, paused);
        _mask = mask;
        _paused = paused;
      }
      if (!_closed && !initial) {
        final host = _host();
        if (oldMask != _mask || oldPaused.contains(host) != _paused.contains(host)) _reload();
      }
    } on Exception catch (error) {
      log('Configuring website blocking failed', error: error);
    } finally {
      _updating = false;
    }
  }

  void dispose() {
    _closed = true;
    webBlocking.removeListener(_update);
  }
}
