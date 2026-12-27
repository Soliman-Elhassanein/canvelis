import 'dart:async';
import 'dart:developer' show log;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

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
      required this.frames, PictureMemory? memory}) : memory = memory ?? PictureMemory() {
    this.memory.join(this, onResume: _resume, onWarning: _warn);
  }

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
  static const _pictureWait = Duration(seconds: 3);
  static const _listeningWait = Duration(milliseconds: 500);

  final _windows = <int, WebTab>{};
  final _built = <int, WebWindow>{};
  final _pinned = <int>{};
  final _leaving = <int>{};
  final _renewing = <int, Future<void>>{};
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
    final tab = _tabOf(id);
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

  WebTab _tabOf(int id) => WebTab(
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

  Future<Uint8List?> picture(int id, double zoom) async => (_windows[id]?..zoom = zoom)?.picture();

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
    if (states.containsKey(_used)) _used = null;
    final gone = <WebTab>[];
    for (final MapEntry(key: id, value: tab) in _windows.entries.toList()) {
      final state = states[id];
      if (state == null && engine.webAddress(id) != null) {
        if (_pinned.add(id)) _latest(id);
        if (id == _used && !shown.contains(id) && tab.mayListen) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (id == _used) release();
          });
        }
        if (id == _used || _leaving.contains(id)) continue;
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
        if (_pinned.contains(id) && tab.live && id != _awake && !_leaving.contains(id)) id,
    ];
    _rests.want(const [], later: live.where((id) => id != _used).take(math.max(0, live.length - liveLimit)));
  }

  void _latest(int id) => _windows[id] = _windows.remove(id)!;

  Future<void> _rest(int id) async {
    if (!_windows.containsKey(id)) return;
    _leaving.add(id);
    await _renew(id);
    _leaving.remove(id);
    if (_disposed || id == _used || id == _awake || !_pinned.contains(id)) return;
    _windows[id]!.rest();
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
      ..focus.removeListener(_focusMoved)
      ..attended = false;
    tab.page?.answer(allow: false);
    if (tab.focus.hasFocus) tab.focus.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
    if (tab.mayListen) unawaited(_renewing[id] = _silence(id, tab));
    _saveMoves();
    frames.changed(FrameReason.website);
  }

  void _saveMoves() {
    if (!_moved) return;
    _moved = false;
    controller.edited();
  }

  Future<void> _silence(int id, WebTab tab) async {
    _leaving.add(id);
    final picture = tab.settled ? await _pictureOf(tab, _listeningWait) : null;
    _leaving.remove(id);
    if (!_disposed && id != _used) tab.close();
    await _still();
    _keep(id, tab, picture);
    unawaited(_renewing.remove(id));
  }

  Future<Map<int, Uint8List>> areaPictures(Iterable<EmbedFrame> embeds, Rect area) async {
    final pictures = <int, Uint8List>{};
    for (final embed in embeds) {
      if (embed.kind != EmbedKind.web || !embed.pictureRect.overlaps(area)) continue;
      final tab = _windows[embed.id];
      if (tab == null || !tab.live) continue;
      final size = tab.shownSize;
      final picture = tab.settled && tab.page?.loading == false ? await _pictureOf(tab, _pictureWait) : null;
      if (picture == null || !tab.live || size != tab.shownSize) throw StateError('Website unavailable');
      pictures[embed.assetId] = picture;
    }
    return pictures;
  }

  Future<void> renewPictures() {
    _saveMoves();
    return Future.wait([
      for (final MapEntry(key: id, value: tab) in _windows.entries)
        if (_pinned.contains(id) && (tab.live || _renewing.containsKey(id))) _renew(id),
    ]);
  }

  Future<void> _renew(int id) =>
      _renewing[id] ??= _takePicture(id).whenComplete(() {
        _renewing.remove(id);
      });

  Future<void> _takePicture(int id) async {
    final tab = _windows[id]!;
    Uint8List? picture;
    Size? size;
    do {
      await _still();
      if (_disposed || !tab.live || !tab.settled) return;
      size = tab.shownSize;
      picture = await _pictureOf(tab, _pictureWait);
      await _still();
    } while (!_disposed && tab.shownSize != size);
    _keep(id, tab, picture);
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

  Future<Uint8List?> _pictureOf(WebTab tab, Duration wait) async {
    try {
      return await tab.picture().timeout(wait);
    } catch (error) {
      log('Taking the picture of a website failed', error: error);
      return null;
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
