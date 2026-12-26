import 'dart:async';

import 'package:flutter/widgets.dart';

import '../ai/answer.dart';
import '../ai/client.dart';
import '../ai/keys.dart';
import '../ai/service.dart';
import '../canvas_prefs.dart';

class VisualDraft {
  VisualDraft(this.target, this.prefs, this.changed, this.accept);

  final int target;
  final CanvasPrefs prefs;
  final VoidCallback changed;
  final bool Function((String, int, int), VisualAnswer) accept;
  final words = TextEditingController();
  final key = TextEditingController();
  final model = TextEditingController();
  final address = TextEditingController();
  final keys = AiKeys();
  AiClient client = const AiClient();
  late AiService service = prefs.settings.aiService;
  bool configuring = false;
  bool saved = false;
  bool memoryOnly = false;
  bool details = false;
  bool busy = false;
  AiFault? fault;
  VisualProgress? progress;
  int seconds = 0;
  Completer<void>? _checking;
  Timer? _timer;
  StreamSubscription<VisualEvent>? _stream;
  int _generation = 0;
  int _lookup = 0;

  bool get waiting => _timer != null;
  String? get endpoint => service.customAddress ? address.text.trim() : null;
  VisualRequest request(String code) {
    final settings = prefs.settings;
    return VisualRequest(words.text, code: code.isEmpty ? null : code, service: settings.aiService, model: settings.aiModel);
  }

  void configure(bool open) {
    configuring = open;
    fault = null;
    final settings = prefs.settings;
    if (open) {
      select(settings.aiService, settings.aiModel, settings.aiAddress);
    } else {
      _lookup++;
      key.clear();
      changed();
    }
  }

  void select(AiService next, String name, String url) {
    service = next;
    model.text = name;
    address.text = url.isEmpty ? next.address : url;
    lookup();
  }

  Future<void> lookup() async {
    final ticket = ++_lookup;
    key.clear();
    memoryOnly = false;
    saved = false;
    fault = null;
    changed();
    if (!configuring || endpoint == '') return;
    try {
      final found = await keys.read(service, address: endpoint);
      if (ticket != _lookup) return;
      saved = found.key != null;
      memoryOnly = found.memoryOnly;
    } on AiFault catch (error) {
      if (ticket != _lookup) return;
      fault = error;
    }
    changed();
  }

  Future<void> save({bool remove = false}) async {
    if (busy) return;
    busy = true;
    fault = null;
    changed();
    final ticket = ++_generation;
    _lookup++;
    final url = endpoint;
    final name = model.text.trim();
    final secret = key.text.trim();
    try {
      if (remove) {
        await keys.save(service, null, address: url);
        memoryOnly = false;
        saved = false;
      } else {
        final value = saved ? (await keys.read(service, address: url)).key ?? '' : secret;
        if (ticket != _generation) return;
        if (name.isEmpty || url == '') throw AiFault.address;
        if (!service.customAddress && value.isEmpty) throw AiFault.wrongKey;
        _checking = Completer<void>();
        await client.checkKey(service, value, address: url, cancel: _checking!.future);
        if (ticket != _generation) return;
        if (!saved && value.isNotEmpty) memoryOnly = !await keys.save(service, value, address: url);
        if (ticket != _generation) return;
        unawaited(prefs.keep(prefs.settings.copyWith(aiService: service, aiModel: name, aiAddress: url ?? '')));
        configuring = false;
        key.clear();
      }
    } on AiFault catch (error) {
      if (ticket == _generation) fault = error;
    } finally {
      if (ticket == _generation) {
        _checking = null;
        busy = false;
        changed();
      }
    }
  }

  Future<void> send((String, int, int) before) async {
    if (busy || words.text.trim().isEmpty || configuring) return;
    final ticket = ++_generation;
    final ask = request(before.$1);
    final url = ask.service.customAddress ? prefs.settings.aiAddress : null;
    busy = true;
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
        configure(true);
        return;
      }
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        seconds = timer.tick;
        changed();
      });
      _stream = client
          .generate(ask, key: found.key ?? '', address: url)
          .listen(
            (event) {
              if (ticket != _generation) return;
              switch (event) {
                case VisualProgress():
                  progress = event;
                  changed();
                case VisualAnswer():
                  stop();
                  if (accept(before, event)) {
                    words.clear();
                    details = false;
                  } else {
                    fault = AiFault.incomplete;
                  }
                  changed();
              }
            },
            onError: (Object error) {
              if (ticket != _generation) return;
              fault = error is AiFault ? error : AiFault.malformed;
              stop();
            },
            onDone: () {
              if (ticket != _generation) return;
              fault = AiFault.incomplete;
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
    _lookup++;
    _checking?.complete();
    _checking = null;
    _timer?.cancel();
    _timer = null;
    unawaited(_stream?.cancel());
    _stream = null;
    busy = false;
    changed();
  }

  void dispose() {
    stop();
    for (final field in [words, key, model, address]) {
      field.dispose();
    }
  }
}
