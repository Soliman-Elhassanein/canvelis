import 'dart:async';
import 'dart:io';

import 'package:canvelis/ai/keys.dart';
import 'package:canvelis/ai/service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const secret = 'fake-test-secret';
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('secure storage separates services and supports removal', () async {
    final values = <String, String>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      final name = call.arguments['key'] as String;
      switch (call.method) {
        case 'read':
          return values[name];
        case 'write':
          values[name] = call.arguments['value'] as String;
        case 'delete':
          values.remove(name);
        default:
          fail(call.method);
      }
      return null;
    });
    final keys = AiKeys();
    expect(await keys.save(AiService.claude, secret), true);
    expect((await keys.read(AiService.claude)).key, secret);
    expect((await keys.read(AiService.openAI)).key, isNull);
    await keys.save(AiService.claude, null);
    for (final service in [AiService.other, AiService.ollama, AiService.lmStudio]) {
      await keys.save(service, secret, address: 'https://first.example');
      expect((await keys.read(service, address: 'https://second.example')).key, isNull);
      expect((await keys.read(service, address: 'https://first.example')).key, secret);
      await keys.save(service, null, address: 'https://first.example');
    }
    expect(values, isEmpty);
  });

  test('restore the previous credential when saving settings fails, blocking concurrent reads and writes', () async {
    String? value = 'previous';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'read') return value;
      value = call.arguments['value'] as String?;
      return null;
    });
    final keys = AiKeys();
    const service = AiService.openAI;
    final writes = keys.pendingWrites(service);
    await expectLater(
      keys.save(
        service,
        null,
        commit: () async {
          expect(writes.value, 1);
          expect(value, isNull);
          await expectLater(keys.read(service), throwsA(AiFault.storage));
          await expectLater(keys.save(service, 'other'), throwsA(AiFault.storage));
          throw AiFault.saveFailed;
        },
      ),
      throwsA(AiFault.saveFailed),
    );
    expect(writes.value, 0);
    expect(value, 'previous');
    expect((await keys.read(service)).key, 'previous');
  });

  test('missing keyring keeps the key only in memory and redacts diagnostics', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => throw PlatformException(code: 'Libsecret error', message: secret),
    );
    final logs = <String>[];
    final writes = <String>[];
    await runZoned(
      () => IOOverrides.runZoned(
        () async {
          final keys = AiKeys();
          await expectLater(keys.read(AiService.claude), throwsA(AiFault.storage));
          expect(await keys.save(AiService.claude, secret), false);
          final saved = await AiKeys().read(AiService.claude);
          expect(saved.key, secret);
          expect(saved.memoryOnly, true);
          expect(saved.toString(), isNot(contains(secret)));
          await keys.save(AiService.claude, null);
          expect((await keys.read(AiService.claude)).key, isNull);
        },
        createFile: (path) {
          writes.add(path);
          throw StateError("Unexpected file access");
        },
      ),
      zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) => logs.add(line)),
    );
    expect(writes, isEmpty);
    expect(logs.join(), isNot(contains(secret)));
  }, skip: !Platform.isLinux);
}
