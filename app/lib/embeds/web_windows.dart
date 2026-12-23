import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/web_address.dart';
import '../screens/canvas_toast.dart' show ShowCanvasToast;
import '../src/rust/api.dart' show EmbedKind, FloatingEmbedOut, FloatingState, SkipReason;
import 'embed_messages.dart';
import 'web_sheet.dart';
import 'web_tab.dart';
import 'web_window.dart';

class WebWindows {
  WebWindows({required this.engine, required this.controller, required this.start, required this.sites, required this.accepts});

  final RustEngine engine;
  final CanvasController controller;
  final WebPage Function(String address) start;
  final MicrophoneSites sites;
  final bool Function(PointerDownEvent event) accepts;

  final _windows = <int, ({WebTab tab, Widget window})>{};

  Widget window(int id) => _of(id).window;

  void open(int id) => _of(id).tab.open();

  Future<Uint8List?> picture(int id) async => _windows[id]?.tab.picture();

  ({WebTab tab, Widget window}) _of(int id) => _windows[id] ??= _make(id);

  ({WebTab tab, Widget window}) _make(int id) {
    final tab = WebTab(
      address: engine.webAddress(id)!,
      start: start,
      sites: sites,
      onSettled: (address) => controller.setWebAddress(id, address),
    );
    return (tab: tab, window: WebWindow(key: ObjectKey(tab), tab: tab, accepts: accepts));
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
    _of(id).tab.open();
  }

  void follow(List<FloatingEmbedOut> embeds) {
    if (_windows.isEmpty) return;
    final states = {for (final e in embeds) if (e.kind == EmbedKind.web) e.id: e.state};
    final gone = [for (final id in _windows.keys) if ((states[id] ?? FloatingState.closed) == FloatingState.closed) id];
    final tabs = [for (final id in gone) _windows.remove(id)!.tab];
    if (tabs.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => tabs.forEach(_finish));
    for (final MapEntry(key: id, value: (:tab, window: _)) in _windows.entries) {
      tab.page?.show(states[id] == FloatingState.open);
    }
  }

  static void _finish(WebTab tab) => tab.dispose();

  void dispose() {
    for (final (:tab, window: _) in _windows.values) {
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
