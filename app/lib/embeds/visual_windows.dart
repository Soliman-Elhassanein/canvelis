import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas_prefs.dart';
import '../src/rust/api.dart' show EmbedFrame, FloatingEmbedOut, FloatingState;

const visualCodeBytes = 200000;

class VisualWindows {
  VisualWindows({required this.engine, required this.prefs, required this.edited, required this.frames, required this.accepts,
    required this.start});

  final RustEngine engine;
  final CanvasPrefs prefs;
  final VoidCallback edited;
  final FrameOwner frames;
  final bool Function(PointerDownEvent) accepts;
  final SealedPage Function(String) start;
  final focus = FocusNode();
  int? id;
  SealedPage? page;
  bool editing = false;
  bool asking = false;
  String? failure;
  String _code = '';
  bool _pinned = false;
  bool _disposed = false;
  int _generation = 0;
  Timer? _first;
  Future<void> _saving = Future.value();
  Future<void> _stopped = Future.value();

  int? get pinned => _pinned ? id : null;

  void _changed() {
    if (!_disposed) frames.changed(FrameReason.website);
  }

  void edit(int target) {
    final visual = engine.visual(target);
    if (visual == null) return;
    unawaited(rest());
    id = target;
    _code = visual.$1;
    editing = true;
    _changed();
  }

  void save(int target, String code) {
    if (!editing || target != id || code.trim().isEmpty || utf8.encode(code).length > visualCodeBytes) return;
    if (engine.visual(target)?.$1 != _code) return;
    if (!engine.saveVisual(target, code, first: _code.isEmpty)) return;
    edited();
    _run(target, code);
  }

  void choose(int target, int version) {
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
    if (code.isEmpty && Platform.isLinux) return edit(target);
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
    if (current.trouble != null || current.error != null) {
      scheduleMicrotask(() {
        if (page != current) return;
        failure = current.error ?? switch (current.trouble) {
          WebTrouble.unsafe => "Canvelis couldn't isolate this visual, so it didn't run.",
          WebTrouble.crashed => 'This visual stopped answering, so it was shut down. The rest of your canvas is untouched.',
          _ => "This visual can't run here.",
        };
        _close();
        _changed();
      });
    } else if (!current.loading) {
      _first ??= Timer(const Duration(milliseconds: 250), _picture);
    }
  }

  void _picture() {
    final target = id;
    if (target == null || page?.loading != false) return;
    final image = page?.picture.value?.clone();
    if (image == null) return;
    final code = _code;
    _saving = _saving.then((_) async {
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
    _first?.cancel();
    _first = null;
    final old = page;
    page = null;
    if (old != null) {
      old.dispose();
      _stopped = old.stopped;
    }
  }

  Future<void> rest() {
    if (id != null) {
      _generation++;
      _picture();
      _close();
      id = null;
      editing = false;
      asking = false;
      failure = null;
      _changed();
    }
    return Future.wait([_saving, _stopped]);
  }

  void follow(List<FloatingEmbedOut> floating, List<EmbedFrame> cards, Size viewport) {
    final target = id;
    if (target == null) return;
    final window = floating.where((e) => e.id == target).firstOrNull;
    _pinned = window == null;
    final shown = window != null ? window.state == FloatingState.open :
        cards.any((e) => e.id == target && e.pictureRect.overlaps(Offset.zero & viewport));
    if (!shown || engine.visual(target)?.$1 != _code) unawaited(rest());
  }

  void dispose() {
    _disposed = true;
    _close();
    focus.dispose();
  }
}
