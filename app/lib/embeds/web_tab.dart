import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../canvas/adapters/web_page.dart';
import '../canvas/app/web_address.dart';

abstract interface class MicrophoneSites {
  bool allows(String origin);
  void set(String origin, {required bool allowed});
}

class WebTab extends ChangeNotifier {
  WebTab({required this._address, required this.start, required this.sites, required this.onSettled});

  final WebPage Function(String address) start;
  final MicrophoneSites sites;
  final ValueChanged<String> onSettled;
  final focus = FocusNode(debugLabel: 'website');
  final viewKey = GlobalKey();

  static const _pictureSide = 4096;

  final String _address;
  WebPage? _page;

  WebPage? get page => _page;

  String get address => _page?.address ?? _address;

  bool get microphoneAllowed => _page != null && sites.allows(webOrigin(address));

  void open() => go(address);

  void go(String address) {
    if (_page case final page?) {
      page.go(address);
      return;
    }
    _page = start(address)..addListener(_follow);
    notifyListeners();
  }

  Future<Uint8List?> picture() async {
    final page = _page;
    final view = viewKey.currentContext;
    if (page == null || page.trouble != null || view == null) return null;
    final pixelRatio = MediaQuery.devicePixelRatioOf(view);
    if (await page.systemPicture() case final png?) return png;
    final shown = viewKey.currentContext?.findRenderObject();
    if (shown is! RenderRepaintBoundary || shown.size.isEmpty) return null;
    final image = await shown.toImage(pixelRatio: math.min(pixelRatio, _pictureSide / shown.size.longestSide));
    try {
      return (await image.toByteData(format: ui.ImageByteFormat.png))?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  void _follow() {
    final page = _page!;
    if (page.asking && sites.allows(webOrigin(page.address))) {
      page.answer(allow: true);
      return;
    }
    if (!page.loading && page.trouble == null) onSettled(page.address);
    notifyListeners();
  }

  void answerMicrophone({required bool allow}) {
    if (allow) sites.set(webOrigin(address), allowed: true);
    _page?.answer(allow: allow);
  }

  void takeBackMicrophone() {
    sites.set(webOrigin(address), allowed: false);
    _page?.reload();
    notifyListeners();
  }

  @override
  void dispose() {
    _page?.dispose();
    focus.dispose();
    super.dispose();
  }
}
