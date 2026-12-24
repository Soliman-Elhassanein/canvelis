import 'dart:async';
import 'dart:developer' show log;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/web_address.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/pinned_card.dart';
import '../screens/canvas_toast.dart' show ShowCanvasToast;
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, FloatingEmbedOut, FloatingState, SkipReason;
import 'embed_messages.dart';
import 'embed_title.dart';
import 'web_sheet.dart';
import 'web_tab.dart';
import 'web_window.dart';

class WebWindows {
  WebWindows({required this.engine, required this.controller, required this.start, required this.sites, required this.accepts,
      required this.images, required this.refresh});

  final RustEngine engine;
  final CanvasController controller;
  final WebPage Function(String address) start;
  final MicrophoneSites sites;
  final bool Function(PointerDownEvent event) accepts;

  final EmbedImages images;
  final VoidCallback refresh;

  static const restingLimit = 3;
  static const _pictureWait = Duration(seconds: 3);

  final _windows = <int, WebTab>{};
  final _built = <int, WebWindow>{};
  int? _used;
  Future<void>? _leaving;
  double _zoom = 1;
  int _historySteps = 0;
  bool _disposed = false;

  int? get used => _used;

  bool get leaving => _leaving != null;

  Widget window(int id, EmbedTitle title, double zoom) {
    final tab = this.tab(id);
    final built = _built[id];
    if (built != null && built.tab == tab && built.title.name == title.name && built.zoom == zoom) return built;
    return _built[id] = WebWindow(key: ObjectKey(tab), tab: tab, accepts: accepts, title: title, zoom: zoom);
  }

  WebTab tab(int id) => _windows[id] ??= WebTab(
    address: engine.webAddress(id)!,
    start: start,
    sites: sites,
    onSettled: (address) => controller.setWebAddress(id, address),
  );

  void open(int id) => tab(id).open();

  Future<Uint8List?> picture(int id, double zoom) async => _windows[id]?.picture(zoom: zoom);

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

  void follow(List<FloatingEmbedOut> embeds, {List<EmbedFrame> pinned = const []}) {
    if (_windows.isEmpty) return;
    _zoom = pinned.where((embed) => embed.id == _used).firstOrNull?.pageZoom ?? _zoom;
    final states = {for (final e in embeds) if (e.kind == EmbedKind.web) e.id: e.state};
    if (states.containsKey(_used)) _used = null;
    final gone = <WebTab>[];
    for (final MapEntry(key: id, value: tab) in _windows.entries.toList()) {
      final state = states[id];
      if (state == null && engine.webAddress(id) != null) {
        if (id != _used) _rest(id, tab);
      } else if (state == null || state == FloatingState.closed) {
        _windows.remove(id);
        if (id == _used) _used = null;
        gone.add(tab);
      } else {
        tab.wake();
        tab.page?.show(state == FloatingState.open);
      }
    }
    _built.removeWhere((id, _) => !_windows.containsKey(id));
    if (gone.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => gone.forEach(_finish));
  }

  void _rest(int id, WebTab tab) {
    if (tab.page == null || tab.resting) return;
    _windows[id] = _windows.remove(id)!;
    tab.rest();
    final resting = [for (final tab in _windows.values) if (tab.resting) tab];
    for (final oldest in resting.take(math.max(0, resting.length - restingLimit))) {
      oldest.close();
    }
  }

  Future<void> use(int id, [String? address]) async {
    if (_used == id && _leaving == null) return;
    await leave();
    if (_disposed || engine.webAddress(id) == null) return;
    _used = id;
    controller.clearSelection();
    final tab = this.tab(id)..open(address);
    refresh();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_used == id) tab.focus.requestFocus();
    });
  }

  Future<void> leave() => _leaving ??= _leave().whenComplete(() => _leaving = null);

  Future<void> _leave() async {
    final id = _used;
    if (id == null) return;
    final tab = this.tab(id);
    final steps = _historySteps;
    tab.page?.answer(allow: false);
    Uint8List? picture;
    do {
      while (!_disposed && engine.gestureActive()) {
        await WidgetsBinding.instance.endOfFrame;
      }
      if (!_disposed && _used == id && tab.settled) picture = await _pictureOf(tab);
    } while (!_disposed && engine.gestureActive());
    if (_disposed || _used != id) return;
    if (picture != null && steps == _historySteps && controller.renewWeb(id, tab.savedAddress, picture)) await _shown(id);
    if (_disposed || _used != id) return;
    _used = null;
    if (tab.focus.hasFocus) tab.focus.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
    tab.returnTo(engine.webAddress(id) ?? tab.savedAddress);
    refresh();
  }

  Future<Uint8List?> _pictureOf(WebTab tab) async {
    try {
      return await tab.picture(zoom: _zoom).timeout(_pictureWait);
    } catch (error) {
      log('Taking the picture of a website failed', error: error);
      return null;
    }
  }

  Future<void> _shown(int id) async {
    final picture = engine.listEmbeds().firstWhere((embed) => embed.id == id).assetId;
    for (var frames = 0; frames < 30 && !_disposed && !images.has(picture); frames++) {
      refresh();
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  void followHistory() {
    _historySteps++;
    for (final MapEntry(key: id, value: tab) in _windows.entries) {
      if (id == _used) continue;
      if (engine.webAddress(id) case final address?) tab.returnTo(address);
    }
  }

  static void _finish(WebTab tab) => tab.dispose();

  void dispose() {
    _disposed = true;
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
