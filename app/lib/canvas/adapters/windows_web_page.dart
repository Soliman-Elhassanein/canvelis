import 'dart:async';
import 'dart:convert';
import 'dart:developer' show log;

import 'package:flutter/services.dart';
import 'package:webview_windows/webview_windows.dart';

import 'local_store_io.dart';
import 'web_blocking.dart';
import 'web_page.dart';

class WindowsWebPage extends WebPage {
  WindowsWebPage(super.address) {
    unawaited(_prepare());
  }

  static Future<void>? _environment;
  static bool _environmentReady = false;

  final controller = WebviewController();
  bool _ready = false;
  bool _resting = false;
  String? _script;
  late final _blocking = PageBlocking(_configure, () => Uri.parse(currentAddress).host, reload);

  Future<void> _configure(int mask, List<String> paused) async {
    final source = await controller.configureBlocking(mask, paused);
    if (disposed) return;
    final old = _script;
    if (old != null) await controller.removeScriptToExecuteOnDocumentCreated(old);
    _script = null;
    if (!disposed && source != null && source.isNotEmpty) {
      _script = await controller.addScriptToExecuteOnDocumentCreated('$source(${jsonEncode(paused)})');
    }
  }

  bool get ready => _ready;

  Future<void> _prepare() async {
    try {
      if (!_environmentReady) {
        await (_environment ??= WebviewController.initializeEnvironment(userDataPath: '${dataDirectory()}\\web'));
        _environmentReady = true;
      }
      if (disposed) return;
      await controller.initialize();
    } on PlatformException catch (error) {
      log('Starting WebView2 failed', error: error);
      _environment = null;
      fail(WebTrouble.cannotStart);
      return;
    }
    if (disposed) {
      await controller.dispose();
      return;
    }
    controller.url.listen((url) => follow(address: url));
    controller.historyChanged.listen((history) => follow(canGoBack: history.canGoBack, canGoForward: history.canGoForward));
    controller.loadingState.listen((state) {
      if (state == LoadingState.loading) {
        started();
      } else {
        follow(loading: false);
      }
    });
    controller.onLoadError.listen((error) {
      if (error != WebErrorStatus.WebErrorStatusOperationCanceled) fail(WebTrouble.unreachable);
    });
    await controller.setPopupWindowPolicy(WebviewPopupWindowPolicy.sameWindow);
    if (includesBlocking && !disposed) await _blocking.start();
    if (disposed) {
      await controller.dispose();
      return;
    }
    _ready = true;
    go(address);
    if (_resting) rest();
  }

  Future<WebviewPermissionDecision> permission(String url, WebviewPermissionKind kind, bool isUserInitiated) async {
    if (kind != WebviewPermissionKind.microphone) return WebviewPermissionDecision.deny;
    final allowed = Completer<bool>();
    ask(allowed.complete);
    return await allowed.future ? WebviewPermissionDecision.allow : WebviewPermissionDecision.deny;
  }

  @override
  void go(String address) {
    requested(address);
    if (_ready) {
      unawaited(controller.loadUrl(address));
    } else if (trouble == WebTrouble.cannotStart && !disposed) {
      started();
      unawaited(_prepare());
    }
  }

  @override
  void back() => unawaited(controller.goBack());

  @override
  void forward() => unawaited(controller.goForward());

  @override
  void reload() => _ready && trouble == null ? unawaited(controller.reload()) : go(address);

  @override
  void stop() {
    if (_ready) unawaited(controller.stop());
  }

  @override
  void show(bool visible) {}

  @override
  void rest() {
    _resting = true;
    if (_ready) changePlayback(controller.suspend, quiet: () async { await controller.executeScript(quietMedia); });
  }

  @override
  void wake() {
    _resting = false;
    if (_ready) changePlayback(controller.resume);
  }

  @override
  void dispose() {
    if (includesBlocking) _blocking.dispose();
    if (_ready) unawaited(controller.dispose());
    super.dispose();
  }
}
