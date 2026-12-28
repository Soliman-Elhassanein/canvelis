import 'dart:async';

import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../../storage_access.dart';
import '../app/web_address.dart';
import 'web_blocking.dart';
import 'web_page.dart';

class SystemWebPage extends WebPage {
  SystemWebPage(super.address) {
    unawaited(_prepare());
  }

  static const _microphone = OptionalMethodChannel('canvelis/microphone');
  static const _pages = MethodChannel('canvelis/web_page');
  static final _allowedScheme = RegExp('^(https?|about|blob|data):', caseSensitive: false);

  late final controller = WebViewController(onPermissionRequest: _permission);

  PageBlocking? _blocking;
  bool _preparing = true;

  Future<void> _prepare() async {
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.setOnJavaScriptAlertDialog((_) async {});
    await controller.setOnJavaScriptConfirmDialog((_) async => false);
    await controller.setOnJavaScriptTextInputDialog((_) async => '');
    if (controller.platform case AndroidWebViewController android) {
      await android.setOnShowFileSelector(_pickFiles);
    }
    await controller.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (request) =>
          _allowedScheme.hasMatch(request.url) ? NavigationDecision.navigate : NavigationDecision.prevent,
      onPageStarted: (_) => started(),
      onPageFinished: (_) => unawaited(_settle(loading: false)),
      onUrlChange: (change) => unawaited(_settle(address: change.url)),
      onWebResourceError: _failed,
    ));
    if (includesBlocking && !disposed && controller.platform is AndroidWebViewController) {
      webBlocking.addListener(_updateBlocking);
      if (webBlocking.enabled) await _updateBlocking();
    }
    if (includesBlocking && !disposed && controller.platform is WebKitWebViewController) {
      final blocking = PageBlocking(
        (mask, paused) => configureWebKitBlocking(_id, mask, paused),
        () => Uri.parse(currentAddress).host,
        reload,
      );
      _blocking = blocking;
      await blocking.start();
    }
    _preparing = false;
    if (!disposed) go(address);
  }

  bool _choosingFiles = false;

  @override
  bool get choosingFiles => _choosingFiles;

  Future<List<String>> _pickFiles(FileSelectorParams params) async {
    if (disposed || _choosingFiles || params.mode == FileSelectorMode.save) return [];
    _choosingFiles = true;
    try {
      final files = await storageAccessChannel.invokeListMethod<String>('pickWebFiles', {
        'multiple': params.mode == FileSelectorMode.openMultiple,
        'types': params.acceptTypes,
      });
      return disposed ? [] : files ?? [];
    } finally {
      _choosingFiles = false;
    }
  }

  Future<void> _updateBlocking() async {
    await const MethodChannel('canvelis/web_blocking').invokeMethod<void>('configure', {
      'id': _id,
      ...webBlocking.configuration,
    });
  }

  Future<void> _settle({String? address, bool? loading}) async {
    if (address != null) follow(address: address);
    final back = await controller.canGoBack();
    final forward = await controller.canGoForward();
    follow(loading: loading, canGoBack: back, canGoForward: forward);
  }

  void _failed(WebResourceError error) {
    if (error.isForMainFrame != true || _cancelled.contains(error.errorCode)) return;
    fail(error.errorType == WebResourceErrorType.webContentProcessTerminated ? WebTrouble.crashed : WebTrouble.unreachable);
  }

  static const _cancelled = {-999, 102};

  void _permission(WebViewPermissionRequest request) {
    if (request.types.length != 1 || request.types.single != WebViewPermissionResourceType.microphone) {
      unawaited(request.deny());
      return;
    }
    ask((allowed) => unawaited(_answerMicrophone(request, allowed)));
  }

  Future<void> _answerMicrophone(WebViewPermissionRequest request, bool allowed) async {
    final granted = allowed && (await _microphone.invokeMethod<bool>('request') ?? true);
    await (granted ? request.grant() : request.deny());
  }

  @override
  void go(String address) {
    requested(address);
    if (_preparing && controller.platform is WebKitWebViewController) return;
    started();
    final referer = webReferer(address);
    unawaited(controller.loadRequest(
      Uri.parse(address),
      headers: referer == null ? const {} : {'Referer': referer},
    ));
  }

  @override
  void back() => unawaited(controller.goBack());

  @override
  void forward() => unawaited(controller.goForward());

  @override
  void reload() => trouble == null && webReferer(address) == null ? unawaited(controller.reload()) : go(address);

  @override
  void stop() {
    unawaited(controller.runJavaScript('window.stop()'));
    follow(loading: false);
  }

  @override
  void show(bool visible) {}

  int get _id => switch (controller.platform) {
    WebKitWebViewController(:final webViewIdentifier) || AndroidWebViewController(:final webViewIdentifier) => webViewIdentifier,
    _ => throw UnsupportedError('No system web view'),
  };

  @override
  void rest() => changePlayback(() => _pages.invokeMethod<void>('rest', _id),
      quiet: () => controller.runJavaScript(quietMedia));

  @override
  void wake() => changePlayback(() => _pages.invokeMethod<void>('wake', _id));

  @override
  Future<Uint8List?> systemPicture() async =>
      controller.platform is WebKitWebViewController ? await _pages.invokeMethod<Uint8List>('take', _id) : null;

  @override
  void dispose() {
    _blocking?.dispose();
    if (includesBlocking && controller.platform is AndroidWebViewController) webBlocking.removeListener(_updateBlocking);
    unawaited(controller.loadRequest(Uri.parse('about:blank')));
    super.dispose();
  }
}

Future<void> configureWebKitBlocking(int id, int mask, List<String> paused) =>
    const MethodChannel('canvelis/web_page').invokeMethod<void>('configureBlocking', {
      'id': id,
      'mask': mask,
      'paused': paused,
    });
