import 'dart:async';

import 'package:canvelis/canvas/adapters/web_blocking.dart';
import 'package:canvelis/canvas/adapters/windows_web_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('WebView2 awaits scripts, updates affected pages and detaches on close', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const prefix = 'io.jns.webview.win';
    messenger.setMockMethodCallHandler(const MethodChannel(prefix), (call) async =>
        call.method == 'initialize' ? {'textureId': 9} : null);
    messenger.setMockMethodCallHandler(const MethodChannel('$prefix/9/events'), (_) async => null);
    final calls = <String>[];
    final added = Completer<String>();
    messenger.setMockMethodCallHandler(const MethodChannel('$prefix/9'), (call) async {
      calls.add(call.method);
      if (call.method == 'configureBlocking') return call.arguments[0] == 0 ? '' : '(paused => {})';
      if (call.method == 'addScriptToExecuteOnDocumentCreated') return added.future;
      return null;
    });
    const url = 'https://a.example.org';
    final off = WindowsWebPage(url);
    await tester.pump();
    expect(calls, ['setPopupWindowPolicy', 'loadUrl']);
    off.dispose();
    await tester.pump();
    calls.clear();
    webBlocking.toggle(4);
    final page = WindowsWebPage(url);
    await tester.pump();
    expect(calls.last, 'addScriptToExecuteOnDocumentCreated');
    expect(calls, isNot(contains('loadUrl')));
    added.complete('id');
    await tester.pump();
    expect(calls.last, 'loadUrl');
    webBlocking.toggleHost('b.example.org');
    await tester.pump();
    expect(calls, isNot(contains('reload')));
    webBlocking.toggleHost('a.example.org');
    await tester.pump();
    expect(calls.last, 'reload');
    webBlocking.toggle(4);
    await tester.pump();
    expect(calls.sublist(calls.length - 3), ['configureBlocking', 'removeScriptToExecuteOnDocumentCreated', 'reload']);
    page.dispose();
    await tester.pump();
    calls.clear();
    webBlocking.toggleHost('a.example.org');
    webBlocking.toggleHost('b.example.org');
    await tester.pump();
    expect(calls, isEmpty);
  });
}
