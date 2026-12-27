import 'dart:async';

import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:canvelis/canvas/adapters/windows_web_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a new address retries WebView2 once and the latest address wins', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const prefix = 'io.jns.webview.win';
    final ready = Completer<void>();
    var environments = 0;
    var controllers = 0;
    messenger.setMockMethodCallHandler(const MethodChannel(prefix), (call) async {
      if (call.method == 'initializeEnvironment' && ++environments == 1) {
        throw PlatformException(code: 'cannotStart');
      }
      if (call.method == 'initialize') {
        controllers++;
        await ready.future;
        return {'textureId': 9};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('$prefix/9/events'), (_) async => null);
    final calls = <String>[];
    messenger.setMockMethodCallHandler(const MethodChannel('$prefix/9'), (call) async {
      calls.add(call.method == 'loadUrl' ? call.arguments as String : call.method);
      return null;
    });

    final page = WindowsWebPage('https://first.example');
    addTearDown(page.dispose);
    await tester.pump();
    expect(page.trouble, WebTrouble.cannotStart);
    page.go('https://second.example');
    await tester.pump();
    expect(page.trouble, isNull);
    expect(environments, 2);
    page.stop();
    page.go('https://latest.example');
    page.reload();
    await tester.pump();
    expect(controllers, 1);
    expect(calls, isEmpty);
    ready.complete();
    await tester.pump();
    expect(calls, ['setPopupWindowPolicy', 'https://latest.example']);
    page.stop();
    page.reload();
    await tester.pump();
    expect(calls.skip(2), ['stop', 'reload']);
    expect(controllers, 1);
  });
}
