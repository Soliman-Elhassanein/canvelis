import 'dart:io';

import 'package:canvelis/updates/update_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late UpdateStateStore store;

  setUp(() {
    root = Directory.systemTemp.createTempSync('canvelis-updates-');
    store = UpdateStateStore('${root.path}/updates');
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('every field survives a save and a load', () {
    final state = UpdateState(
      lastCheck: DateTime.fromMillisecondsSinceEpoch(1765300000000),
      checkCount: 4,
      ready: const ReadyUpdate(version: '0.3.0', package: 'linux-appimage', path: '/u/a', sha256: 'ab'),
      pending: const PendingUpdate(version: '0.2.0', previousVersion: '0.1.0', previousPath: '/u/p'),
      launchAttempts: 1,
      rolledBack: const ['0.1.5'],
      justUpdatedTo: '0.2.0',
      rolledBackFrom: '0.1.5',
      noticeShownFor: '0.3.0',
    );
    store.saveSync(state);
    final loaded = store.loadSync();
    expect(loaded.toJson(), state.toJson());
  });

  test('a missing file reads as empty', () {
    expect(store.loadSync().toJson(), const UpdateState().toJson());
  });

  test('a corrupt or wrongly shaped file reads as empty and does not throw', () {
    Directory(store.folder).createSync(recursive: true);
    for (final junk in ['{not json', '[1,2]', '{"launchAttempts": "two", "rolledBack": 5, "ready": 3}']) {
      File('${store.folder}/state.json').writeAsStringSync(junk);
      final loaded = store.loadSync();
      expect(loaded.launchAttempts, 0, reason: junk);
      expect(loaded.ready, isNull, reason: junk);
      expect(loaded.rolledBack, isEmpty, reason: junk);
    }
  });

  test('a write that fails leaves the old state in place', () {
    store.saveSync(const UpdateState(checkCount: 7));
    Directory('${store.folder}/state.json.tmp').createSync();
    expect(() => store.saveSync(const UpdateState(checkCount: 8)), throwsA(isA<FileSystemException>()));
    expect(store.loadSync().checkCount, 7);
  });

  test('clear flags remove one-time notes and finished updates', () {
    const state = UpdateState(
      ready: ReadyUpdate(version: '1.0.0', package: 'linux-deb', path: 'p', sha256: 's'),
      justUpdatedTo: '1.0.0',
    );
    final cleared = state.copyWith(clearReady: true, clearJustUpdatedTo: true);
    expect(cleared.ready, isNull);
    expect(cleared.justUpdatedTo, isNull);
  });
}
