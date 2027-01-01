import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../canvas/adapters/browser_excerpt.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/app/web_address.dart';

abstract interface class MicrophoneSites {
  bool allows(String origin);
  void set(String origin, {required bool allowed});
}

class WebTab extends ChangeNotifier {
  WebTab({required this._address, required this.start, required this.sites, required this.onSettled,
      this.onExcerpt, this.foreground});

  final ValueChanged<BrowserExcerpt?>? onExcerpt;
  final bool Function()? foreground;
  final _excerpts = <BrowserExcerpt>{};

  void revokeExcerpt() {
    for (final excerpt in _excerpts.toList()) {
      excerpt.dispose();
    }
  }

  void requestExcerpt() {
    final source = _page;
    final receive = onExcerpt;
    if (source == null || receive == null) return;
    bool current() => identical(source, _page) && live && attended && !source.disposed &&
        !source.loading && !source.asking && !source.choosingFiles && source.trouble == null &&
        foreground?.call() == true && WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (!current()) return receive(null);
    final selection = source.takeVerifiedSelection();
    if (selection == null) return receive(null);
    if (!current() || !selection.valid) {
      selection.dispose();
      return receive(null);
    }
    late final AppLifecycleListener lifecycle;
    late final BrowserExcerpt excerpt;
    excerpt = BrowserExcerpt(selection.text, () => current() && selection.valid, () {
      _excerpts.remove(excerpt);
      lifecycle.dispose();
      selection.dispose();
    });
    lifecycle = AppLifecycleListener(onStateChange: (_) => excerpt.dispose());
    _excerpts.add(excerpt);
    receive(excerpt);
  }

  final WebPage Function(String address) start;
  final MicrophoneSites sites;
  final ValueChanged<String> onSettled;
  final focus = FocusNode(debugLabel: 'website');
  final viewKey = GlobalKey();

  static const _pictureSide = 4096;

  String _address;
  WebPage? _page;
  bool _settled = false;
  bool _resting = false;
  bool attended = true;
  double zoom = 1;

  WebPage? get page => _page;

  bool get resting => _resting;

  bool get live => _page != null && !_resting;

  bool get settled => _settled;

  String get savedAddress => _address;

  String get address => _resting ? _address : _page?.address ?? _address;

  bool get microphoneAllowed => _page != null && sites.allows(webOrigin(address));

  bool get mayListen => _page?.mayListen(allowed: microphoneAllowed) ?? false;

  void open([String? address]) {
    if (_page == null) {
      go(address ?? this.address);
    } else {
      wake();
    }
  }

  void go(String address) {
    if (_page case final page?) {
      revokeExcerpt();
      page.go(address);
      return;
    }
    final page = _page = start(address);
    if (onExcerpt != null) {
      page.onSelectionAction = () {
        final state = WidgetsBinding.instance.lifecycleState;
        if (identical(_page, page) && live && attended && foreground?.call() == true &&
            (state == null || state == AppLifecycleState.resumed)) {
          onExcerpt?.call(null);
        }
      };
    }
    page.addListener(_follow);
    notifyListeners();
  }

  void rest() {
    final page = _page;
    if (page == null || _resting) return;
    page.answer(allow: false);
    if (page.trouble != null || mayListen) {
      close();
      return;
    }
    revokeExcerpt();
    _resting = true;
    page.rest();
    notifyListeners();
  }

  void wake() {
    if (!_resting) return;
    _resting = false;
    _page!.wake();
    notifyListeners();
  }

  void close() {
    final page = _page;
    if (page == null) return;
    revokeExcerpt();
    page.onSelectionAction = null;
    _page = null;
    _settled = false;
    _resting = false;
    page.removeListener(_follow);
    notifyListeners();
    WidgetsBinding.instance.addPostFrameCallback((_) => page.dispose());
  }

  void returnTo(String address) {
    if (address == _address) return;
    _address = address;
    close();
    notifyListeners();
  }

  Size? get shownSize => viewKey.currentContext?.size;

  Future<Uint8List?> picture() async {
    final page = _page;
    final view = viewKey.currentContext;
    if (page == null || page.trouble != null || view == null) return null;
    final pixelRatio = MediaQuery.devicePixelRatioOf(view) * math.max(1, zoom);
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
    revokeExcerpt();
    final page = _page!;
    if (_resting) {
      if (page.trouble != null) close();
      return;
    }
    if (!attended && mayListen) {
      close();
      page.go('about:blank');
      return;
    }
    if (page.asking && (!attended || sites.allows(webOrigin(page.address)))) {
      page.answer(allow: attended);
      return;
    }
    if (!page.loading && page.trouble == null) {
      _settled = true;
      if (_address != page.address) onSettled(_address = page.address);
    }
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
    revokeExcerpt();
    _page?.dispose();
    focus.dispose();
    super.dispose();
  }
}
