import 'dart:async';

import 'package:canvelis/canvas/adapters/system_web_page.dart';
import 'package:canvelis/canvas/adapters/web_blocking.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('WebKit waits for the latest configuration and reloads only the affected host', (tester) async {
    final calls = <Object?>[];
    final compiled = Completer<void>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('canvelis/web_page'), (call) async {
      expect(call.method, 'configureBlocking');
      calls.add(call.arguments);
      await compiled.future;
      return null;
    });
    var reloads = 0;
    final page = PageBlocking((mask, paused) => configureWebKitBlocking(17, mask, paused), () => 'a.example', () => reloads++);
    webBlocking.toggle(2);
    var ready = false;
    final start = page.start().then((_) => ready = true);
    webBlocking.toggle(4);
    await tester.pump();
    expect(ready, isFalse);
    compiled.complete();
    await start;
    expect(calls, [
      {'id': 17, 'mask': 2, 'paused': []},
      {'id': 17, 'mask': 6, 'paused': []},
    ]);
    webBlocking.toggleHost('sub.a.example');
    await tester.pump();
    expect(reloads, 0);
    webBlocking.toggleHost('a.example');
    await tester.pump();
    expect(reloads, 1);
    page.dispose();
    webBlocking.toggle(2);
    webBlocking.toggle(4);
    webBlocking.toggleHost('a.example');
    webBlocking.toggleHost('sub.a.example');
    await tester.pump();
    expect(calls, hasLength(4));
  });
}
