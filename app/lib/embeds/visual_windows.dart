import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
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

const visualCodeBytes = 200000;

class VisualWindows {
  VisualWindows({required this.engine, required this.prefs, required this.edited, required this.frames, required this.accepts,
    required this.openAiSettings, required this.start, required this.focusCanvas});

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

  void _changed() {
    if (!_disposed) frames.changed(FrameReason.website);
  }

  VisualDraft? prompt;
  final _receipts = <(int, Digest), (String, double?)>{};
  (String, double?)? receipt(int target, String code) => _receipts[(target, sha256.convert(utf8.encode(code)))];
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
    prompt = VisualDraft(target, prefs, _changed, (before, answer, current) async {
      while (current() && engine.gestureActive()) {
        await frames.drawn;
      }
      if (!current() || engine.visual(target) != before) return AiFault.changed;
      if (!engine.saveVisual(target, answer.code, first: before.$1.isEmpty)) return AiFault.saveFailed;
      final last = page?.picture.value?.clone();
      _receipts[(target, sha256.convert(utf8.encode(answer.code)))] = (prompt!.words.text, answer.dollars);
      edited();
      _run(target, answer.code);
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

  void _run(int target, String? approval) {
    final visual = engine.visual(target);
    if (visual == null || _disposed) return;
    final code = visual.$1;
    if (code.isEmpty && Platform.isLinux) return ask(target);
    if (prompt?.target != target) closePrompt();
    unawaited(rest());
    id = target;
    _code = code;
    final hash = sha256.convert(utf8.encode(code)).toString();
    if (!Platform.isLinux) {
      failure = "Visuals can't run on this device.";
    } else if (approval != code && !prefs.settings.visualHashes.contains(hash)) {
      asking = true;
    } else {
      if (!prefs.settings.visualHashes.contains(hash)) {
        unawaited(prefs.keep(prefs.settings.copyWith(visualHashes: {...prefs.settings.visualHashes, hash})));
      }
      unawaited(_launch(target, code, _generation));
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
    prompt?.dispose();
    _close();
    draft.dispose();
    codeFocus.dispose();
    promptFocus.dispose();
    focus.dispose();
  }
}
