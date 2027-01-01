import 'dart:async';

import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/keys.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/screens/ai_settings.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Check extends AiClient {
  final seen = <String>[];
  Completer<void>? pending;
  bool reject = false;

  @override
  Future<void> checkKey(AiService service, String key, {String? address, Future<void>? cancel}) async {
    seen.add(key);
    await pending?.future;
    if (reject) throw AiFault.wrongKey;
  }
}

void main() {
  const store = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const initial = DeviceSettings(aiService: AiService.other, aiAddress: 'https://example.invalid', aiModel: 'one');
  final field = find.byWidgetPredicate((w) => w is TextField && w.obscureText);
  late _Check client;
  late String? account;
  late int saves;
  late bool failRead;
  late bool failSave;
  Completer<void>? first;

  setUp(() {
    client = _Check();
    account = 'a';
    saves = 0;
    failRead = failSave = false;
    first = null;
  });

  Future<void> show(WidgetTester tester, [DeviceSettings config = initial]) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(store, (call) async {
      if (call.method == 'read') {
        if (failRead) throw PlatformException(code: 'locked');
        final result = account;
        final delay = first;
        first = null;
        await delay?.future;
        return result;
      }
      account = call.method == 'delete' ? null : call.arguments['value'] as String;
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AiSettings(
            settings: config,
            client: client,
            onSave: (_) async {
              if (failSave) throw AiFault.saveFailed;
              saves++;
            },
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final button = find.text(label);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    await tester.pump();
  }

  testWidgets('Change with a blank optional key commits anonymous access', (tester) async {
    await show(tester);
    await tap(tester, 'Change');
    await tap(tester, 'Check and save');
    expect(client.seen, ['']);
    expect(account, isNull);
    expect(saves, 1);
  });

  for (final edit in [true, false]) {
    testWidgets('pending lookup respects the key field, edited $edit', (tester) async {
      first = Completer<void>();
      final delay = first!;
      await show(tester);
      if (edit) {
        await tester.enterText(field, 'b');
        delay.complete();
        await tester.pump();
        expect(field, findsOneWidget);
      }
      await tap(tester, 'Check and save');
      if (!edit) delay.complete();
      await tester.pump();
      expect(client.seen, [edit ? 'b' : 'a']);
      expect(account, edit ? 'b' : 'a');
      expect(saves, 1);
    });
  }

  for (final duringSave in [false, true]) {
    testWidgets('failure keeps the prior key and proposed input, saving $duringSave', (tester) async {
      await show(tester);
      await tap(tester, 'Change');
      await tester.enterText(field, 'b');
      client.reject = !duringSave;
      failSave = duringSave;
      await tap(tester, 'Check and save');
      expect(account, 'a');
      expect(saves, 0);
      expect(tester.widget<TextField>(field).controller!.text, 'b');
    });
  }

  testWidgets('unreadable key cannot implicitly validate anonymous access', (tester) async {
    failRead = true;
    await show(tester);
    await tap(tester, 'Check and save');
    expect(client.seen, isEmpty);
    expect(account, 'a');
    expect(saves, 0);
  });

  for (final action in ['dispose', 'model', 'write']) {
    testWidgets('late validation after $action cannot overwrite current settings', (tester) async {
      await show(tester);
      await tap(tester, 'Change');
      await tester.enterText(field, 'b');
      client.pending = Completer<void>();
      await tap(tester, 'Check and save');
      expect(client.seen, ['b']);
      if (action == 'dispose') {
        await tester.pumpWidget(const SizedBox());
      } else if (action == 'model') {
        await show(tester, initial.copyWith(aiModel: 'two'));
      } else {
        await AiKeys().save(initial.aiService, 'c', address: initial.aiAddress);
      }
      client.pending!.complete();
      await tester.pump();
      expect(account, action == 'write' ? 'c' : 'a');
      expect(saves, 0);
    });
  }
}
