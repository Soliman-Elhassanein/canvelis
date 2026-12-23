import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

enum SpeechEnd { finished, stopped, refused }

class Speech {
  Speech() {
    _channel.setMethodCallHandler((call) async {
      final [id as int, finished as bool] = call.arguments as List;
      if (id == _id) _end(finished ? SpeechEnd.finished : SpeechEnd.refused);
    });
  }

  static const _channel = MethodChannel('canvelis/speech');

  static bool get available => !kIsWeb && defaultTargetPlatform != TargetPlatform.linux;

  int _id = 0;
  Completer<SpeechEnd>? _saying;

  void _end(SpeechEnd end) {
    _saying?.complete(end);
    _saying = null;
  }

  Future<SpeechEnd> say(String text, {String? language}) async {
    _end(SpeechEnd.stopped);
    final id = ++_id;
    final saying = _saying = Completer();
    var started = false;
    try {
      started = await _channel.invokeMethod<bool>('speak', {'id': id, 'text': text, 'language': language}) ?? false;
    } on PlatformException {
      started = false;
    } on MissingPluginException {
      started = false;
    }
    if (!started && id == _id) _end(SpeechEnd.refused);
    return saying.future;
  }

  void stop() {
    _id++;
    _end(SpeechEnd.stopped);
    unawaited(_channel.invokeMethod<void>('stop').catchError((Object _) {}, test: (error) => error is MissingPluginException));
  }

  void dispose() {
    stop();
    _channel.setMethodCallHandler(null);
  }
}
