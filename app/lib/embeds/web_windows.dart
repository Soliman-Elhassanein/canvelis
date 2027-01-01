import 'dart:async';
import 'dart:collection';
import 'dart:developer' show log;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../canvas/adapters/browser_excerpt.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/web_address.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/picture_memory.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/vello_scheduler.dart';
import '../screens/canvas_toast.dart' show ShowCanvasToast;
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, FloatingEmbedOut, FloatingState, SkipReason;
import 'embed_messages.dart';
import 'embed_title.dart';
import 'web_sheet.dart';
import 'web_tab.dart';
import 'web_window.dart';

class WebWindows implements PictureFile {
  WebWindows({required this.engine, required this.controller, required this.start, required this.sites, required this.accepts,
      required this.frames, this.onExcerpt, PictureMemory? memory}) : memory = memory ?? PictureMemory() {
    this.memory.join(this, onResume: _resume, onWarning: _warn);
  }

  final ValueChanged<BrowserExcerpt?>? onExcerpt;
  final _shown = <int>{};
  final PictureMemory memory;
  final _sizes = <WebTab, int>{};
  final _reopen = <WebTab>{};

  @override
  int get bytes => _windows.values.fold(0, (sum, tab) => sum + (_sizes[tab] ?? 0));

  @override
  int get shownBytes => _windows.values.where((tab) => tab.live).fold(0, (sum, tab) => sum + (_sizes[tab] ?? 0));

  @override
  void letGo(Kept rank, int bytes) {
    if (rank != Kept.spare) return;
    for (final tab in _windows.values) {
      if (bytes <= 0) break;
      if (!tab.resting) continue;
      bytes -= _sizes[tab] ?? 0;
      tab.close();
    }
  }

  void _warn() {
    for (final tab in _windows.values) {
      if (tab.page?.choosingFiles == true) continue;
      if (memory.hidden && tab.live) _reopen.add(tab);
      if (memory.hidden || tab.resting) tab.close();
    }
  }

  void _resume() {
    for (final tab in _reopen) {
      if (_windows.containsValue(tab)) tab.open();
    }
    _reopen.clear();
  }

  void _measure(Duration _) {
    if (_disposed || memory.hidden) return;
    final before = bytes;
    for (final tab in _windows.values) {
      if (!tab.live) continue;
      final context = tab.viewKey.currentContext;
      if (context == null || context.size == null) continue;
      final size = context.size! * View.of(context).devicePixelRatio;
      _sizes[tab] = size.width.ceil() * size.height.ceil() * 4;
    }
    if (bytes != before) {
      memory.room(0, Kept.shown);
      frames.changed(FrameReason.website);
    }
  }

  final RustEngine engine;
  final CanvasController controller;
  final WebPage Function(String address) start;
  final MicrophoneSites sites;
  final bool Function(PointerDownEvent event) accepts;

  final FrameOwner frames;

  static const liveLimit = 3;
  static const restingLimit = 3;
  static const _awakeTime = Duration(seconds: 2);
  static const _captureLimit = 2;
  static const _pictureWait = Duration(seconds: 3);
  static const _listeningWait = Duration(milliseconds: 500);

  final _windows = <int, WebTab>{};
  final _built = <int, WebWindow>{};
  final _pinned = <int>{};
  final _leaving = <WebTab>{};
  final _renewing = <WebTab, Future<void>>{};
  final _waiting = Queue<Completer<void>>();
  int _capturing = 0;
  late final _rests = VelloScheduler<int>(frames.work, _rest);
  bool _moved = false;
  int? _used;
  int? _awake;
  Timer? _sleeps;
  bool _disposed = false;

  int? get used => _used;

  Iterable<WebTab> get visibleTabs => _windows.values.where((tab) => tab.page != null && tab.viewKey.currentContext != null);

  Widget window(int id, EmbedTitle title, double zoom) {
    final tab = this.tab(id);
    final built = _built[id];
    if (built != null && built.tab == tab && built.title.name == title.name && built.zoom == zoom) return built;
    return _built[id] = WebWindow(key: ObjectKey(tab), tab: tab, accepts: accepts, title: title, zoom: zoom);
  }

  WebTab tab(int id) => _windows[id] ??= _start(id);

  WebTab _start(int id) {
    late final WebTab tab;
    tab = _tabOf(id, () => !_disposed && !memory.hidden && identical(_windows[id], tab) &&
        _shown.contains(id) && (!_pinned.contains(id) || _used == id) && tab.viewKey.currentContext != null);
    (bool, bool, bool, bool) state() => (tab.page != null, tab.live, tab.page?.trouble != null, tab.mayListen);
    var last = state();
    return tab
      ..addListener(() {
        if (tab.page == null) _sizes.remove(tab);
        final now = state();
        if (now == last) return;
        last = now;
        frames.changed(FrameReason.website);
      });
  }

  WebTab _tabOf(int id, bool Function() foreground) => WebTab(
    foreground: foreground,
    onExcerpt: onExcerpt,
    address: engine.webAddress(id)!,
    start: start,
    sites: sites,
    onSettled: (address) {
      if (_pinned.contains(id)) {
        if (engine.setWebAddress(id, address)) _moved = true;
      } else {
        controller.setWebAddress(id, address);
      }
    },
  );

  void open(int id) => tab(id).open();

  Future<Uint8List?> picture(int id, double zoom) async {
    final tab = _windows[id];
    if (tab == null) return null;
    tab.zoom = zoom;
    return _pictureOf(id, tab, pin: true);
  }

  Future<void> add(BuildContext context, {required ShowCanvasToast toast, required Rect Function() area, required bool Function() phone}) async {
    if (engine.embedsLeft() == 0) {
      toast(addMessage(0, 1, {SkipReason.embedLimit: 1})!);
      return;
    }
    final address = await askWebAddress(context);
    if (address == null || !context.mounted) return;
    final rect = webWindowRect(area(), phone: phone());
    final id = controller.addWeb(webSite(address), address, [rect.left, rect.top, rect.width, rect.height]);
    if (id == null) {
      toast("Canvelis couldn't add that website.");
      return;
    }
    tab(id).open();
  }

  bool loaded(int id) => _windows[id]?.page != null;

  bool scrolls(int id) => switch (_windows[id]?.page) { final page? => page.trouble == null, null => false };

  void keepAwake(int id) {
    final tab = _windows[id]!;
    if (!tab.resting && id != _awake) return;
    tab.wake();
    _awake = id;
    _sleeps?.cancel();
    _sleeps = Timer(_awakeTime, () {
      _awake = null;
      frames.changed(FrameReason.website);
    });
  }

  bool live(int id) => _pinned.contains(id) && (_windows[id]?.live ?? false);

  void follow(List<FloatingEmbedOut> embeds, {List<EmbedFrame> pinned = const []}) {
    if (_windows.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback(_measure);
    final shown = {for (final embed in pinned) embed.id};
    for (final embed in pinned) {
      _windows[embed.id]?.zoom = embed.pageZoom;
    }
    final states = {for (final e in embeds) if (e.kind == EmbedKind.web) e.id: e.state};
    _shown
      ..clear()
      ..addAll(shown)
      ..addAll(states.keys.where((id) => states[id] == FloatingState.open));
    if (states.containsKey(_used)) _used = null;
    final gone = <WebTab>[];
    for (final MapEntry(key: id, value: tab) in _windows.entries.toList()) {
      final state = states[id];
      if (!_shown.contains(id) || state == null && _used != id || _pinned.contains(id) != (state == null)) {
        tab.revokeExcerpt();
      }
      if (state == null && engine.webAddress(id) != null) {
        if (_pinned.add(id)) _latest(id);
        if (id == _used && !shown.contains(id) && tab.mayListen) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (id == _used) release();
          });
        }
        if (id == _used || _leaving.contains(tab)) continue;
        tab.attended = false;
        if (tab.mayListen) tab.close();
      } else if (state == null || state == FloatingState.closed) {
        _windows.remove(id);
        _pinned.remove(id);
        if (id == _used) _used = null;
        _sizes.remove(tab);
        gone.add(tab);
      } else {
        _pinned.remove(id);
        tab
          ..attended = true
          ..wake()
          ..page?.show(state == FloatingState.open);
      }
    }
    _built.removeWhere((id, _) => !_windows.containsKey(id));
    if (gone.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => gone.forEach(_finish));
    final live = [
      for (final MapEntry(key: id, value: tab) in _windows.entries)
        if (_pinned.contains(id) && tab.live && id != _awake && !_leaving.contains(tab)) id,
    ];
    _rests.want(const [], later: live.where((id) => id != _used).take(math.max(0, live.length - liveLimit)));
  }

  void _latest(int id) => _windows[id] = _windows.remove(id)!;

  Future<void> _rest(int id) async {
    final tab = _windows[id];
    if (tab == null) return;
    _leaving.add(tab);
    await _renew(id, tab);
    _leaving.remove(tab);
    if (_disposed || id == _used || id == _awake || !_pinned.contains(id)) return;
    if (_windows[id] != tab) return;
    tab.rest();
    final resting = [for (final tab in _windows.values) if (tab.resting) tab];
    for (final oldest in resting.take(math.max(0, resting.length - restingLimit))) {
      oldest.close();
    }
  }

  void use(int id, [String? address]) {
    if (_disposed || engine.webAddress(id) == null) return;
    if (id != _used) {
      release();
      _used = id;
      controller.clearSelection();
    }
    final tab = this.tab(id)
      ..attended = true
      ..open(address);
    _latest(id);
    tab.focus
      ..removeListener(_focusMoved)
      ..addListener(_focusMoved)
      ..requestFocus();
    frames.changed(FrameReason.website);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_used == id) tab.focus.requestFocus();
    });
  }

  void _focusMoved() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    if (_windows[_used]?.focus.hasFocus == false) release();
  }

  void release() {
    final id = _used;
    if (id == null) return;
    _used = null;
    final tab = _windows[id]!
      ..revokeExcerpt()
      ..focus.removeListener(_focusMoved)
      ..attended = false;
    tab.page?.answer(allow: false);
    if (tab.focus.hasFocus) tab.focus.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
    if (tab.mayListen) unawaited(_renew(id, tab, silence: true));
    _saveMoves();
    frames.changed(FrameReason.website);
  }

  void _saveMoves() {
    if (!_moved) return;
    _moved = false;
    controller.edited();
  }

  Future<void> _silence(int id, WebTab tab, bool Function() current) async {
    _leaving.add(tab);
    final page = tab.page;
    final picture = await _pictureOf(id, tab, microphone: true);
    if (!current()) return;
    _leaving.remove(tab);
    if (_disposed || _windows[id] != tab || tab.page != page) return;
    final close = id != _used && !tab.attended;
    final address = tab.savedAddress;
    if (close) tab.close();
    await _still();
    if (current() && tab.page == (close ? null : page) && tab.savedAddress == address) _keep(id, tab, picture);
  }

  Future<Map<int, Uint8List>> areaPictures(Iterable<EmbedFrame> embeds, Rect area) async {
    final pictures = <int, Uint8List>{};
    for (final embed in embeds) {
      if (embed.kind != EmbedKind.web || !embed.pictureRect.overlaps(area)) continue;
      final tab = _windows[embed.id];
      if (tab == null || !tab.live) continue;
      final size = tab.shownSize;
      final picture = tab.settled && tab.page?.loading == false ? await _pictureOf(embed.id, tab) : null;
      if (picture == null || !tab.live || size != tab.shownSize) throw StateError('Website unavailable');
      pictures[embed.assetId] = picture;
    }
    return pictures;
  }

  Future<void> renewPictures() {
    _saveMoves();
    return Future.wait([
      for (final MapEntry(key: id, value: tab) in _windows.entries)
        if (_pinned.contains(id) && (tab.live || _renewing.containsKey(tab))) _renew(id, tab),
    ]);
  }

  Future<void> _renew(int id, WebTab tab, {bool silence = false}) {
    final existing = _renewing[tab];
    if (!silence && existing != null) return existing;
    late final Future<void> work;
    bool current() => _renewing[tab] == work;
    final capture = silence ? _silence(id, tab, current) : _takePicture(id, tab, current);
    work = capture.whenComplete(() async {
      if (current()) {
        _renewing.remove(tab);
      } else {
        await _renewing[tab];
      }
    });
    return _renewing[tab] = work;
  }

  Future<void> _takePicture(int id, WebTab tab, bool Function() current) async {
    Uint8List? picture;
    Size? size;
    WebPage? page;
    String address;
    do {
      await _still();
      if (!current() || _disposed || _windows[id] != tab || !tab.live || !tab.settled) return;
      page = tab.page;
      address = tab.savedAddress;
      size = tab.shownSize;
      picture = await _pictureOf(id, tab);
      await _still();
    } while (current() && !_disposed && (tab.shownSize != size || tab.page != page || tab.savedAddress != address));
    if (current() && tab.live) _keep(id, tab, picture);
  }

  void _keep(int id, WebTab tab, Uint8List? picture) {
    if (_disposed || picture == null || _windows[id] != tab) return;
    controller.renewWeb(id, tab.savedAddress, picture);
    frames.changed(FrameReason.website);
  }

  Future<void> _still() async {
    while (!_disposed && engine.gestureActive()) {
      await frames.drawn;
    }
  }

  Future<Uint8List?> _pictureOf(int id, WebTab tab, {bool microphone = false, bool pin = false}) async {
    final page = tab.page;
    final address = tab.savedAddress;
    bool valid() => !_disposed && _windows[id] == tab && tab.live && tab.page == page && tab.savedAddress == address;
    if (!microphone) {
      if (_capturing < _captureLimit) {
        _capturing++;
      } else {
        final ready = Completer<void>();
        _waiting.add(ready);
        await ready.future;
      }
    }
    try {
      if (!valid() || (microphone && !tab.settled)) return null;
      final capture = tab.picture();
      final picture = await (pin ? capture : capture.timeout(microphone ? _listeningWait : _pictureWait));
      return valid() ? picture : null;
    } catch (error) {
      log('Taking the picture of a website failed', error: error);
      return null;
    } finally {
      if (!microphone) {
        if (_waiting.isEmpty) {
          _capturing--;
        } else {
          _waiting.removeFirst().complete();
        }
      }
    }
  }

  void followHistory() {
    for (final MapEntry(key: id, value: tab) in _windows.entries) {
      if (tab.live) {
        engine.setWebAddress(id, tab.savedAddress);
      } else if (engine.webAddress(id) case final address?) {
        tab.returnTo(address);
      }
    }
  }

  static void _finish(WebTab tab) => tab.dispose();

  void dispose() {
    _disposed = true;
    memory.leave(this);
    _rests.close();
    _sleeps?.cancel();
    for (final tab in _windows.values) {
      tab.dispose();
    }
    _windows.clear();
  }
}

Rect webWindowRect(Rect area, {required bool phone}) => Rect.fromCenter(
  center: area.center,
  width: phone ? area.width : math.min(560, area.width),
  height: math.min(phone ? 532 : 620, area.height),
);
