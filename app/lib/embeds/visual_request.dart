import 'dart:async';

import 'package:flutter/widgets.dart';

import '../ai/answer.dart';
import '../ai/client.dart';
import '../ai/keys.dart';
import '../ai/service.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas_prefs.dart';

class VisualDraft {
  VisualDraft(this.target, this.prefs, this.changed, this.start, this.accept);

  final int target;
  final CanvasPrefs prefs;
  final VoidCallback changed;
  final SealedPage Function(String) start;
  Size? size;
  SealedPage? _candidate;
  Completer<void>? _loaded;
  bool fixing = false;
  String? scriptError;
  final Future<AiFault?> Function((String, int, int), VisualAnswer, bool Function()) accept;
  double? height;
  final words = TextEditingController();
  final keys = AiKeys();
  AiClient client = const AiClient();
  bool ready = false;
  bool memoryOnly = false;
  bool details = false;
  bool busy = false;
  AiFault? fault;
  VisualProgress? progress;
  int seconds = 0;
  Timer? _timer;
  StreamSubscription<VisualEvent>? _stream;
  int _generation = 0;

  bool get waiting => _timer != null;
  VisualRequest request(String code) {
    final settings = prefs.settings;
    return VisualRequest(
      words.text,
      code: code.isEmpty ? null : code,
      service: settings.aiService,
      model: settings.aiModel,
    );
  }

  Future<void> refresh({bool saved = false}) async {
    final ticket = ++_generation;
    final settings = prefs.settings;
    final service = settings.aiService;
    try {
      final found = await keys.read(service, address: service.customAddress ? settings.aiAddress : null);
      if (ticket != _generation) return;
      ready = service.customAddress || found.key != null;
      memoryOnly = found.memoryOnly && found.key != null;
      if (saved || !ready || fault == AiFault.storage) fault = null;
    } on AiFault catch (error) {
      if (ticket != _generation) return;
      ready = false;
      fault = error;
    }
    changed();
  }

  SealedPage? takePage() {
    final page = _candidate;
    _candidate = null;
    return page;
  }

  Future<String?> _checkPage(String code) async {
    final room = size;
    if (room == null || room.isEmpty) return null;
    final page = _candidate = start(code);
    final loaded = _loaded = Completer<void>();
    void finish() {
      if (!loaded.isCompleted) loaded.complete();
    }

    void check() {
      if (page.error != null || page.trouble != null) finish();
    }

    page.measured = (_, _) => finish();
    page.addListener(check);
    page.resize(room.width.round(), room.height.round(), 1);
    await loaded.future.timeout(const Duration(seconds: 4), onTimeout: finish);
    if (_candidate != page) return null;
    _loaded = null;
    page.measured = null;
    page.removeListener(check);
    if (page.error != null) {
      if (fixing) scriptError = page.error;
      takePage()?.dispose();
    }
    return page.error;
  }

  Future<void> send((String, int, int) before) async {
    if (busy || words.text.trim().isEmpty || !ready) return;
    final ticket = ++_generation;
    final ask = request(before.$1);
    final url = ask.service.customAddress ? prefs.settings.aiAddress : null;
    busy = true;
    fixing = false;
    scriptError = null;
    fault = null;
    progress = null;
    seconds = 0;
    changed();
    try {
      final found = await keys.read(ask.service, address: url);
      if (ticket != _generation) return;
      memoryOnly = found.memoryOnly;
      if (!ask.service.customAddress && found.key == null) {
        busy = false;
        ready = false;
        changed();
        return;
      }
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        seconds = timer.tick;
        changed();
      });
      _stream = client
          .generate(ask, key: found.key ?? '', address: url, checkPage: _checkPage)
          .listen(
            (event) async {
              if (ticket != _generation) return;
              switch (event) {
                case VisualFixing():
                  fixing = true;
                  progress = null;
                  changed();
                case VisualProgress():
                  progress = event;
                  changed();
                case VisualAnswer():
                  unawaited(_stream?.cancel());
                  _stream = null;
                  final error = await accept(before, event, () => ticket == _generation);
                  if (ticket != _generation) return;
                  fault = error;
                  if (error == null) {
                    words.clear();
                    details = false;
                  }
                  stop();
              }
            },
            onError: (Object error) {
              if (ticket != _generation) return;
              fault = error is AiFault ? error : AiFault.malformed;
              stop();
            },
            onDone: () {
              if (ticket != _generation) return;
              fault = AiFault.malformed;
              stop();
            },
          );
      changed();
    } on AiFault catch (error) {
      if (ticket != _generation) return;
      fault = error;
      stop();
    }
  }

  void stop() {
    _generation++;
    if (_loaded case final loaded? when !loaded.isCompleted) loaded.complete();
    _loaded = null;
    takePage()?.dispose();
    _timer?.cancel();
    _timer = null;
    unawaited(_stream?.cancel());
    _stream = null;
    busy = false;
    changed();
  }

  void dispose() {
    stop();
    words.dispose();
  }
}
