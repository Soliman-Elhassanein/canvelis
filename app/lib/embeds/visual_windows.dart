import 'dart:async';
import 'dart:convert';
import 'dart:developer' show log;
import 'dart:io';
import 'dart:math' as math;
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
  VisualWindows({this.change, this.editingSource, required this.pinnedRect, required this.engine, required this.prefs, required this.edited, required this.frames, required this.accepts,
    required this.openAiSettings, required this.start, required this.focusCanvas, required this.hand, required this.canvasInput});

  final Future<void> Function(AiClient) openAiSettings;
  final RustEngine engine;
  final Rect? Function(int) pinnedRect;
  final VoidCallback focusCanvas;
  final CanvasPrefs prefs;
  final ValueChanged<int>? editingSource;
  final bool Function(int, String)? change;
  final VoidCallback edited;
  final FrameOwner frames;
  final bool Function(PointerDownEvent) accepts;
  final SealedPage Function(String) start;
  final focus = FocusNode();
  int? id;
  SealedPage? page;
  final codeFocus = FocusNode();
  final _entries = <int, VisualDraft>{};
  int? editing;
  final draft = TextEditingController();
  bool asking = false;
  String? failure;
  String _code = '';
  int? pinned;
  bool _disposed = false;
  int _generation = 0;
  Timer? _first;
  final _snapshots = <(int, String, _View?), ui.Image>{};
  int? _encoding;
  Future<void>? _saving;
  Future<void>? _stopped;

  final bool Function() hand;
  final void Function(PointerEvent, {bool draw}) canvasInput;
  final _codes = <int, (String, String)>{};
  _View? _measuring;
  _View? _refreshing;
  double _pending = 0;
  final _places = <_View, _Place?>{};
  Timer? _pause;
  Timer? _finishProbe;
  Timer? _sleep;
  SealedPage? _probe;
  _View? _playing;
  Size? _pendingResize;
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
      _discardPictures(target);
      _pendingResize = size;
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
    _refreshing = null;
    _pending = 0;
    final probe = _probe;
    if (probe == null) return;
    _probe = null;
    probe.dispose();
    _stopped = probe.stopped;
  }

  final _fresh = <int, Rect>{};
  Rect area = Rect.zero;
  bool phone = false;

  void _fitFirst(int target, SealedPage current) {
    if (!_fresh.containsKey(target)) return;
    final limit = phone ? 340 : area.width.floor().clamp(340, 680);
    current.fit(limit, (width, height) {
      final before = _fresh.remove(target);
      if (before == null || _disposed || page != current || id != target || area.isEmpty) return;
      final fallback = width == 0 || height == 0;
      final w = (fallback ? 420.0 : width).clamp(340.0, limit.toDouble());
      final h = (fallback ? 320.0 : height + embedBarHeight).clamp(200.0, area.height.clamp(200.0, 520.0));
      final zoom = math.min(1.0, math.min(area.width / w, area.height / h));
      final size = Size(w, h) * zoom;
      final origin = before.center - size.center(Offset.zero);
      final left = origin.dx.clamp(area.left, math.max(area.left, area.right - size.width)).toDouble();
      final top = origin.dy.clamp(area.top, math.max(area.top, area.bottom - size.height)).toDouble();
      if (engine.moveFloatingEmbed(target, [left, top, size.width, size.height], width: w, commit: true)) {
        edited();
        _changed();
      }
    });
  }

  void _discardPictures(int target) {
    if (_encoding == target) _encoding = null;
    _snapshots.removeWhere((key, image) {
      if (key.$1 != target) return false;
      image.dispose();
      return true;
    });
  }

  void resized(int target, Size size) {
    if (_disposed || !Platform.isLinux || size.isEmpty) return;
    _discardPictures(target);
    if (id == target && page != null) {
      _pendingResize = size;
      _first?.cancel();
      _first = Timer(const Duration(milliseconds: 250), _picture);
      return;
    }
    final code = engine.visual(target)?.$1;
    if (code == null || code.isEmpty) return;
    final view = _view(target, code, size);
    if (!prefs.settings.visualHashes.contains(view.$2)) return;
    _stopProbe();
    _refreshing = view;
    _pause = Timer(Duration.zero, () async {
      await _stopped;
      if (_refreshing != view || _disposed || _probe != null) return;
      if (engine.visual(target)?.$1 != code || !prefs.settings.visualHashes.contains(view.$2)) {
        _stopProbe();
        return;
      }
      final probe = _probe = start(code);
      _finishProbe = Timer(const Duration(seconds: 4), _stopProbe);
      var settled = false;
      Future<void> ready() async {
        final image = probe.picture.value;
        if (probe.loading || probe != _probe || image == null || image.width != view.$3 || image.height != view.$4) return;
        if (!settled) {
          if (_pause?.isActive != true) {
            _pause = Timer(const Duration(milliseconds: 250), () {
              settled = true;
              unawaited(ready());
            });
          }
          return;
        }
        probe.removeListener(ready);
        probe.picture.removeListener(ready);
        _finishProbe?.cancel();
        if (probe.trouble == null && probe.error == null) {
          _save(target, code, image.clone(), refresh: view);
        }
        await _saving;
        if (_probe == probe) _stopProbe();
      }
      probe.addListener(ready);
      probe.picture.addListener(ready);
      probe.resize(view.$3, view.$4, 1);
    });
  }

  void measure(int target, Size size, bool Function() stillOver, {double? by}) {
    if (_disposed || _refreshing != null || id != null || editing == target || !Platform.isLinux || size.isEmpty) return;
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
  ui.Image? previous;

  void leaveDraft() {
    final draft = prompt;
    if (draft == null || _entries[draft.target] != draft) return;
    prompt = null;
    if (pinned == draft.target && id != draft.target && editing != draft.target) pinned = null;
    _changed();
  }

  void closePrompt() {
    if (prompt == null) return;
    if (_entries[prompt!.target] == prompt) {
      prompt!.stop();
    } else {
      prompt!.dispose();
    }
    prompt = null;
    _changed();
  }

  Rect draftRect(int target, Rect saved, double zoom) {
    final height = (_entries[target]?.entryHeight ?? 0) * zoom;
    if (height <= saved.height) return saved;
    return Rect.fromLTWH(saved.left, saved.top, saved.width, height);
  }

  bool hasEntry(int target) => _entries.containsKey(target);

  VisualDraft entry(int target) => _entries.putIfAbsent(target, () => _makeDraft(target));

  void ask(int target, {bool focusWords = true}) {
    if (prompt?.target == target) return;
    final visual = engine.visual(target);
    if (visual == null) return;
    closePrompt();
    cancel();
    if (id != target) unawaited(rest());
    editingSource?.call(target);
    prompt = visual.$1.isEmpty ? entry(target) : _makeDraft(target);
    if (visual.$1.isNotEmpty) prompt!.revealAt = pinnedRect(target);
    if (focusWords) prompt!.wordsFocus.requestFocus();
    if (!prompt!.busy) unawaited(prompt!.refresh());
    _changed();
  }

  VisualDraft _makeDraft(int target) {
    late final VisualDraft draft;
    draft = VisualDraft(target, prefs, _changed, start, (before, answer, current) async {
      while (current() && engine.gestureActive()) {
        await frames.drawn;
      }
      if (!current() || engine.visual(target) != before) return AiFault.changed;
      if (!engine.saveVisual(target, answer.code, first: before.$1.isEmpty)) return AiFault.saveFailed;
      final last = page?.picture.value?.clone();
      edited();
      _run(target, answer.code, measured: draft.takePage());
      previous = last;
      return null;
    });
    return draft;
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
    editingSource?.call(target);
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
    final empty = prompt?.target == target && engine.visual(target)?.$1 == '';
    if ((!empty && target != editing) || code.trim().isEmpty || utf8.encode(code).length > visualCodeBytes) return;
    final visual = engine.visual(target);
    if (visual == null || !engine.saveVisual(target, code, first: visual.$1.isEmpty)) return;
    if (empty) closePrompt();
    if (!empty) _fresh.remove(target);
    cancel();
    edited();
    _run(target, code);
  }

  void choose(int target, int version) {
    closePrompt();
    if (!engine.chooseVisualVersion(target, version)) return;
    _fresh.remove(target);
    edited();
    use(target);
  }

  void confirm(int target) {
    if (asking && target == id && engine.visual(target)?.$1 == _code) _run(target, _code);
  }

  void use(int target) => _run(target, null);

  void runApproved(int target, String code) {
    _fresh.remove(target);
    _run(target, code);
  }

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
        _fitFirst(target, measured);
        _status();
      }
    }
    _changed();
  }

  Future<void> _launch(int target, String code, int generation) async {
    await _stopped;
    if (_disposed || generation != _generation || engine.visual(target)?.$1 != code) return;
    page = start(code)..addListener(_status);
    _fitFirst(target, page!);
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
    if (target == null || page?.loading != false) {
      _first?.cancel();
      _first = null;
      return;
    }
    final picture = page!.picture;
    picture.removeListener(_picture);
    final image = picture.value;
    final view = _playing;
    final size = _pendingResize ?? (view == null ? null : Size(view.$3.toDouble(), view.$4.toDouble()));
    final scale = _pendingResize == null ? null : page!.viewScale;
    if (image == null || size != null && !fitsVisualViewport(image, size, scale: scale)) {
      picture.addListener(_picture);
      return;
    }
    _pendingResize = null;
    _save(target, _code, image.clone());
  }

  void _save(int target, String code, ui.Image image, {_View? refresh}) {
    final key = (target, code, refresh);
    _snapshots[key]?.dispose();
    _snapshots[key] = image;
    _saving ??= Future.microtask(_flush);
  }

  Future<void> _flush() async {
    while (_snapshots.isNotEmpty) {
      final key = _snapshots.keys.first;
      final (target, code, refresh) = key;
      final image = _snapshots.remove(key)!;
      _encoding = target;
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        if (!_disposed && _encoding == target && !_snapshots.containsKey(key) && (refresh == null || refresh == _refreshing) &&
            bytes != null && engine.visual(target)?.$1 == code && engine.setVisualPicture(target, bytes.buffer.asUint8List())) {
          edited();
          _changed();
        }
      } catch (error, stack) {
        log('Saving a visual failed', error: error, stackTrace: stack);
      } finally {
        _encoding = null;
        image.dispose();
      }
    }
    _saving = null;
  }

  void _close() {
    _sleep?.cancel();
    _sleep = null;
    _playing = null;
    _pendingResize = null;
    previous?.dispose();
    previous = null;
    _first?.cancel();
    _first = null;
    final old = page;
    page = null;
    if (old != null) {
      old.picture.removeListener(_picture);
      old.dispose();
      _stopped = old.stopped;
    }
  }

  void done() => unawaited(rest(refreshResize: true));

  Future<void> rest({bool refreshResize = false}) async {
    _stopProbe();
    final target = id;
    if (target != null) {
      _generation++;
      _picture();
      final pending = _pendingResize;
      _close();
      id = null;
      if (pinned != editing) pinned = null;
      asking = false;
      failure = null;
      if (refreshResize && pending != null && engine.visual(target)?.$1 == _code) resized(target, pending);
      _changed();
    }
    await Future.wait([?_saving, ?_stopped]);
  }

  void follow(List<FloatingEmbedOut> floating, List<EmbedFrame> cards, Size viewport) {
    if (pinned case final target? when prompt?.target == target && engine.visual(target)?.$1 == '') {
      final window = floating.where((e) => e.id == target).firstOrNull;
      if (window != null) {
        final rect = window.rect;
        _fresh[target] = Rect.fromLTWH(rect[0], rect[1], rect[2], rect[3]);
      }
    }
    for (final target in _fresh.keys.toList()) {
      final window = floating.where((e) => e.id == target).firstOrNull;
      final original = _fresh[target]!;
      if (window == null || window.rect[2] != original.width || window.rect[3] != original.height ||
          window.pageWidth != original.width || window.state != FloatingState.open) {
        _fresh.remove(target);
      } else {
        _fresh[target] = Offset(window.rect[0], window.rect[1]) & original.size;
      }
    }
    if (_refreshing case (final target, _, final width, final height)) {
      final window = floating.where((e) => e.id == target).firstOrNull;
      final card = cards.where((e) => e.id == target).firstOrNull;
      final rect = window?.rect ?? card?.rect;
      final layout = window?.pageWidth ?? card?.pageWidth;
      if (window != null && window.state != FloatingState.open || rect == null || layout == null || layout.round() != width ||
          (rect[3] * layout / rect[2] - (window == null ? 0 : embedBarHeight)).round() != height) {
        _stopProbe();
      }
    }
    if (prompt case final draft?) {
      final window = floating.where((e) => e.id == draft.target).firstOrNull;
      if (engine.visual(draft.target) == null || window != null && window.state != FloatingState.open) closePrompt();
    }
    _entries.removeWhere((target, draft) {
      final code = engine.visual(target)?.$1;
      if (code == '') return false;
      if (draft != prompt) draft.dispose();
      return true;
    });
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
    for (final image in _snapshots.values) {
      image.dispose();
    }
    _snapshots.clear();
    _stopProbe();
    prompt?.dispose();
    _close();
    draft.dispose();
    codeFocus.dispose();
    for (final entry in _entries.values) {
      if (entry != prompt) entry.dispose();
    }
    focus.dispose();
  }
}
