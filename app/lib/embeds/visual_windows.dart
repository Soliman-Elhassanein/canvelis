import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../ai/client.dart';
import '../ai/service.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas_prefs.dart';
import '../src/rust/api.dart' show EmbedFrame, FloatingEmbedOut, FloatingState;
import 'visual_request.dart';

typedef _View = (int, String, int, int);
typedef _Place = ({double top, double end});

const visualCodeBytes = 200000;

class VisualWindows {
  VisualWindows({required this.engine, required this.prefs, required this.edited, required this.frames, required this.accepts,
    required this.openAiSettings, required this.start, required this.focusCanvas, required this.hand, required this.canvasInput});

  final Future<void> Function(AiClient) openAiSettings;
  final RustEngine engine;
  final VoidCallback focusCanvas;
  final CanvasPrefs prefs;
  final VoidCallback edited;
  final FrameOwner frames;
  final bool Function(PointerDownEvent) accepts;
  final SealedPage Function(String) start;
  final focus = FocusNode();
  int? id;
  SealedPage? page;
  final codeFocus = FocusNode();
  final promptFocus = FocusNode();
  int? editing;
  final draft = TextEditingController();
  bool asking = false;
  String? failure;
  String _code = '';
  int? pinned;
  bool _disposed = false;
  int _generation = 0;
  Timer? _first;
  Future<void>? _saving;
  Future<void>? _stopped;

  final bool Function() hand;
  final void Function(PointerEvent, {bool draw}) canvasInput;
  final _codes = <int, (String, String)>{};
  _View? _measuring;
  double _pending = 0;
  final _places = <_View, _Place?>{};
  Timer? _pause;
  Timer? _finishProbe;
  Timer? _sleep;
  SealedPage? _probe;
  _View? _playing;
  int? pad;
  int? touching;
  PointerScrollEvent? canvasWheel;

  bool inUse(int target) => id == target && page != null && _sleep == null;

  String _hash(int target, String code) {
    final cached = _codes[target];
    if (cached != null && cached.$1 == code) return cached.$2;
    final hash = sha256.convert(utf8.encode(code)).toString();
    _codes[target] = (code, hash);
    return hash;
  }

  _View _view(int target, String code, Size size) =>
      (target, _hash(target, code), size.width.round(), size.height.round());

  void layout(int target, Size size) {
    if (prompt?.target == target) prompt!.size = size;
    final current = page;
    if (id != target || current == null) return;
    if (_playing case (_, _, final width, final height)) {
      if (width == size.width.round() && height == size.height.round()) return;
    }
    final view = _view(target, _code, size);
    _playing = view;
    var opening = current.loading;
    if (_places[view] case final saved? when !opening) current.scrollTo(saved.top);
    current.measured = (top, end) {
      if (current != page) return;
      final saved = _places[view];
      if (opening && saved != null) {
        top = saved.top.clamp(0, end);
        if (top > 0) current.scrollTo(top);
      }
      opening = false;
      _places[view] = (top: top, end: end);
    };
  }

  void _stopProbe() {
    _pause?.cancel();
    _finishProbe?.cancel();
    _measuring = null;
    _pending = 0;
    final probe = _probe;
    if (probe == null) return;
    _probe = null;
    probe.dispose();
    _stopped = probe.stopped;
  }

  void measure(int target, Size size, bool Function() stillOver, {double? by}) {
    if (_disposed || id != null || editing == target || !Platform.isLinux || size.isEmpty) return;
    final code = engine.visual(target)?.$1;
    if (code == null || code.isEmpty) return;
    final view = _view(target, code, size);
    if (!prefs.settings.visualHashes.contains(view.$2)) return;
    if (by != null && _measuring == view) {
      _pending += by;
      return;
    }
    if (_places.containsKey(view) || _probe != null) return;
    _pause?.cancel();
    _measuring = view;
    _pending = by ?? 0;
    _pause = Timer(by == null ? const Duration(milliseconds: 500) : Duration.zero, () async {
      await _stopped;
      if (_measuring != view || _disposed || id != null || _probe != null || _places.containsKey(view) ||
          !stillOver() || engine.visual(view.$1)?.$1 != code || !prefs.settings.visualHashes.contains(view.$2)) {
        if (_measuring == view) _measuring = null;
        return;
      }
      _places[view] = null;
      final probe = _probe = start(code);
      _finishProbe = Timer(const Duration(seconds: 4), _stopProbe);
      probe.measured = (top, end) {
        if (probe != _probe) return;
        _places[view] = (top: top, end: end);
        scheduleMicrotask(() {
          if (probe != _probe) return;
          final next = (top + _pending).clamp(0.0, end);
          if (next == top || !stillOver() || engine.visual(target)?.$1 != code ||
              !prefs.settings.visualHashes.contains(view.$2)) {
            _stopProbe();
            return;
          }
          _probe = null;
          _places[view] = (top: next, end: end);
          _run(target, null, measured: probe);
          _restLater(target);
        });
      };
      probe.resize(view.$3, view.$4, 1);
    });
  }

  bool scroll(int target, Size size, double by) {
    if (_disposed || !Platform.isLinux || !by.isFinite || by == 0 || size.isEmpty || editing == target) return false;
    final code = engine.visual(target)?.$1;
    if (code == null || code.isEmpty) return false;
    final view = _view(target, code, size);
    if (!prefs.settings.visualHashes.contains(view.$2)) return false;
    final place = _places[view];
    if (place == null) return false;
    final top = (place.top + by).clamp(0.0, place.end);
    if (place.end == 0) return false;
    if (top == place.top) {
      if (id == target && _sleep != null) _restLater(target);
      return true;
    }
    if (id != target) use(target);
    if (asking || failure != null) return false;
    _places[view] = (top: top, end: place.end);
    if (_playing == view && page?.loading == false) page!.scrollTo(top);
    _restLater(target);
    return true;
  }

  void _restLater(int target) {
    _sleep?.cancel();
    _sleep = Timer(const Duration(seconds: 2), () {
      if (touching != target) unawaited(rest());
    });
  }

  void lift(int target) {
    if (touching != target) return;
    touching = null;
    if (id == target && _sleep?.isActive == false) unawaited(rest());
  }

  void pressed(int target) {
    if (target != id || _sleep == null) return;
    _sleep?.cancel();
    _sleep = null;
    _changed();
  }

  void _changed() {
    if (!_disposed) frames.changed(FrameReason.website);
  }

  VisualDraft? prompt;
  final _receipts = <(int, String), (String, double?)>{};
  (String, double?)? receipt(int target, String code) => _receipts[(target, _hash(target, code))];
  ui.Image? previous;

  void closePrompt() {
    if (prompt == null) return;
    prompt!.dispose();
    prompt = null;
    _changed();
  }

  void ask(int target) {
    if (prompt?.target == target) return;
    final visual = engine.visual(target);
    if (visual == null) return;
    closePrompt();
    cancel();
    if (id != target) unawaited(rest());
    promptFocus.requestFocus();
    prompt = VisualDraft(target, prefs, _changed, start, (before, answer, current) async {
      while (current() && engine.gestureActive()) {
        await frames.drawn;
      }
      if (!current() || engine.visual(target) != before) return AiFault.changed;
      if (!engine.saveVisual(target, answer.code, first: before.$1.isEmpty)) return AiFault.saveFailed;
      final last = page?.picture.value?.clone();
      _receipts[(target, _hash(target, answer.code))] = (prompt!.words.text, answer.dollars);
      edited();
      _run(target, answer.code, measured: prompt!.takePage());
      previous = last;
      return null;
    });
    unawaited(prompt!.refresh());
    _changed();
  }

  void send() {
    final draft = prompt;
    if (draft == null || draft.busy) return;
    final visual = engine.visual(draft.target);
    if (visual != null) unawaited(draft.send(visual));
  }

  void edit(int target) {
    closePrompt();
    final visual = engine.visual(target);
    if (visual == null) return;
    unawaited(rest());
    editing = target;
    draft.text = visual.$1;
    codeFocus.requestFocus();
    _changed();
  }

  void cancel() {
    editing = null;
    draft.clear();
    _changed();
  }

  void save(int target, String code) {
    if (target != editing || code.trim().isEmpty || utf8.encode(code).length > visualCodeBytes) return;
    final visual = engine.visual(target);
    if (visual == null || !engine.saveVisual(target, code, first: visual.$1.isEmpty)) return;
    cancel();
    edited();
    _run(target, code);
  }

  void choose(int target, int version) {
    closePrompt();
    if (!engine.chooseVisualVersion(target, version)) return;
    edited();
    use(target);
  }

  void confirm(int target) {
    if (asking && target == id && engine.visual(target)?.$1 == _code) _run(target, _code);
  }

  void use(int target) => _run(target, null);

  void _run(int target, String? approval, {SealedPage? measured}) {
    final visual = engine.visual(target);
    if (visual == null || _disposed) return;
    final code = visual.$1;
    if (code.isEmpty && Platform.isLinux) return ask(target);
    if (prompt?.target != target) closePrompt();
    unawaited(rest());
    id = target;
    _code = code;
    final hash = _hash(target, code);
    if (!Platform.isLinux) {
      failure = "Visuals can't run on this device.";
    } else if (approval != code && !prefs.settings.visualHashes.contains(hash)) {
      asking = true;
    } else {
      if (!prefs.settings.visualHashes.contains(hash)) {
        unawaited(prefs.keep(prefs.settings.copyWith(visualHashes: {...prefs.settings.visualHashes, hash})));
      }
      if (measured == null) {
        unawaited(_launch(target, code, _generation));
      } else {
        page = measured..addListener(_status);
        _status();
      }
    }
    _changed();
  }

  Future<void> _launch(int target, String code, int generation) async {
    await _stopped;
    if (_disposed || generation != _generation || engine.visual(target)?.$1 != code) return;
    page = start(code)..addListener(_status);
    _changed();
  }

  void _status() {
    final current = page;
    if (current == null) return;
    if (current.trouble != null) {
      scheduleMicrotask(() {
        if (page != current) return;
        failure = switch (current.trouble) {
          WebTrouble.unsafe => "Canvelis couldn't isolate this visual, so it didn't run.",
          WebTrouble.crashed => 'This visual stopped answering, so it was shut down. The rest of your canvas is untouched.',
          _ => "This visual can't run here.",
        };
        _close();
        _changed();
      });
    } else {
      if (current.error != null && failure == null) {
        failure = current.error;
        _changed();
      }
      if (!current.loading) _first ??= Timer(const Duration(milliseconds: 250), _picture);
    }
  }

  void dismiss() {
    page?.error = null;
    failure = null;
    _changed();
  }

  void _picture() {
    final target = id;
    if (target == null || page?.loading != false) return;
    final image = page?.picture.value?.clone();
    if (image == null) return;
    final code = _code;
    _saving = (_saving ?? Future.value()).then((_) async {
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        if (!_disposed && bytes != null && engine.visual(target)?.$1 == code &&
            engine.setVisualPicture(target, bytes.buffer.asUint8List())) {
          edited();
          _changed();
        }
      } finally {
        image.dispose();
      }
    });
  }

  void _close() {
    _sleep?.cancel();
    _sleep = null;
    _playing = null;
    previous?.dispose();
    previous = null;
    _first?.cancel();
    _first = null;
    final old = page;
    page = null;
    if (old != null) {
      old.dispose();
      _stopped = old.stopped;
    }
  }

  Future<void> rest() async {
    _stopProbe();
    if (id != null) {
      _generation++;
      _picture();
      _close();
      id = null;
      if (pinned != editing) pinned = null;
      asking = false;
      failure = null;
      _changed();
    }
    await Future.wait([?_saving, ?_stopped]);
  }

  void follow(List<FloatingEmbedOut> floating, List<EmbedFrame> cards, Size viewport) {
    if (prompt case final draft?) {
      final window = floating.where((e) => e.id == draft.target).firstOrNull;
      if (engine.visual(draft.target) == null || window != null && window.state != FloatingState.open) closePrompt();
    }
    final editor = editing;
    if (editor != null && engine.visual(editor) == null) cancel();
    final target = id;
    pinned = target ?? editing ?? prompt?.target;
    if (floating.any((e) => e.id == pinned)) pinned = null;
    if (target == null) return;
    final window = floating.where((e) => e.id == target).firstOrNull;
    final shown = window != null ? window.state == FloatingState.open :
        cards.any((e) => e.id == target && e.pictureRect.overlaps(Offset.zero & viewport));
    if (!shown || engine.visual(target)?.$1 != _code) unawaited(rest());
  }

  void dispose() {
    _disposed = true;
    _stopProbe();
    prompt?.dispose();
    _close();
    draft.dispose();
    codeFocus.dispose();
    promptFocus.dispose();
    focus.dispose();
  }
}
