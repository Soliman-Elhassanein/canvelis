import 'dart:async';

import 'package:canvelis/screens/answer_actions.dart';
import 'package:canvelis/screens/assistant_chat.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Visual escapes model markup and topics preserve order', () {
    const source = 'Plants\r\n\r\n<script>bad()</script>\n Leaves & roots';
    expect(answerHeadings(source), ['Plants', '<script>bad()</script>', ' Leaves & roots']);
    final html = answerVisual(source);
    expect(html, isNot(contains('<script>')));
    expect(html, contains('&lt;script&gt;'));
    expect(html, contains(' Leaves &amp; roots'));
  });

  testWidgets('unverified and stopped turns have no actions', (tester) async {
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    final lookup = Completer<String?>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (_) => lookup.future,
    );
    final pending = chat.send(const DeviceSettings(), 'Question', null, () => fail('Accepted after stop'));
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: ListenableBuilder(listenable: chat, builder: (_, _) => chat.transcript((_) => const Text('Copy'))),
    )));
    expect(find.text('Question'), findsOneWidget);
    expect(find.text('Copy'), findsNothing);
    chat.stop();
    lookup.complete(null);
    await pending;
    await tester.pump();
    expect(find.text('Copy'), findsNothing);
  });

  testWidgets('math offers both original source and rendered image', (tester) async {
    final added = <AnswerTarget>[];
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: AnswerActions(source: r'$$x^2$$', add: added.add, notice: fail),
    )));
    await tester.tap(find.text('Add to canvas'));
    await tester.pumpAndSettle();
    expect(find.text('Editable source'), findsOneWidget);
    await tester.tap(find.text('Rendered image'));
    await tester.pumpAndSettle();
    expect(added, [AnswerTarget.image]);
  });

  for (final width in [375.0, 820.0, 1440.0]) {
    testWidgets('Copy preserves source and placement requires selection at $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const source = '  α\r\n  *bold*\n';
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      final added = <AnswerTarget>[];
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      await tester.pumpWidget(MaterialApp(home: Scaffold(
        body: ValueListenableBuilder(
          valueListenable: shown,
          builder: (_, active, _) => active
              ? SizedBox(width: 160, child: AnswerActions(source: source, add: added.add, notice: fail))
              : const SizedBox.shrink(),
        ),
      )));
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copied, source);
      await tester.tap(find.text('Add to canvas'));
      await tester.pumpAndSettle();
      expect(added, isEmpty);
      expect(find.text('Rendered image'), findsNothing);
      await tester.tap(find.text('Editable source'));
      await tester.pumpAndSettle();
      expect(added, [AnswerTarget.source]);
      await tester.tap(find.text('Add to canvas'));
      await tester.pumpAndSettle();
      shown.value = false;
      await tester.pump();
      await tester.tap(find.text('Page'));
      await tester.pumpAndSettle();
      expect(added, [AnswerTarget.source]);
    });
  }
}
