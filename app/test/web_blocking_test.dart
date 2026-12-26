import 'dart:io';

import 'package:canvelis/canvas/adapters/web_blocking.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('website switches and exact host pauses survive a restart', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final first = WebBlocking();
    await first.load(dir.path);
    expect(first.enabled, isFalse);
    first.toggle(1);
    first.toggle(4);
    first.toggleHost('a.example.org');
    await first.saved;
    final second = WebBlocking();
    await second.load(dir.path);
    expect(second.selected(1), isTrue);
    expect(second.selected(2), isFalse);
    expect(second.selected(4), isTrue);
    expect(second.allows('a.example.org'), isTrue);
    expect(second.allows('b.example.org'), isFalse);
    expect(second.allows('sub.a.example.org'), isFalse);
    second.toggleHost('a.example.org');
    await second.saved;
    final third = WebBlocking();
    await third.load(dir.path);
    expect(third.allows('a.example.org'), isFalse);
  });
}
