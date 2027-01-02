import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/json_size.dart';
import 'package:canvelis/extensions/store.dart';
import 'package:canvelis/keyboard_shortcuts.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _CountingRecords extends UnmodifiableListView<ExtensionRecord> {
  _CountingRecords(super.source);

  int snapshots = 0;

  @override
  Iterator<ExtensionRecord> get iterator {
    snapshots++;
    return super.iterator;
  }
}

void main() {
  late Directory folder;
  File file() => File('${folder.path}/extensions.json');

  setUp(() => folder = Directory.systemTemp.createTempSync('canvelis-extensions'));
  tearDown(() => folder.deleteSync(recursive: true));

  ExtensionState filled() => ExtensionState(
    records: [
      ExtensionRecord(
        id: 'canvelis.study-tools',
        folder: '/study',
        name: 'Study Tools',
        version: '1.0.0',
        digest: 'one',
        requested: {ExtensionPermission.createMap, ExtensionPermission.readMap},
        enabled: true,
        granted: {ExtensionPermission.createMap},
        denied: {ExtensionPermission.readMap},
        shortcuts: {
          'journey': StoredKey(keyId: LogicalKeyboardKey.keyJ.keyId, control: true),
          'other': null,
        },
        preferences: PreferenceTable({'layout': 'vertical'}, {
          'aa': {'count': 2},
        }),
      ),
    ],
    choices: {
      'key:106:c': (owner: 'canvelis.study-tools', asked: {'', 'canvelis.study-tools'}),
    },
  );

  test('everything the user decided comes back', () async {
    expect(await ExtensionStore(directory: folder.path).save(filled()), isTrue);
    final loaded = await ExtensionStore(directory: folder.path).load();
    expect(loaded.toJson(), filled().toJson());
    loaded.forget('canvelis.study-tools');
    expect([loaded.records, loaded.choices], [isEmpty, isEmpty]);
  });

  test('saves land in the order they were made', () async {
    final store = ExtensionStore(directory: folder.path);
    final state = filled();
    final saves = <Future<bool>>[];
    for (var i = 0; i < 20; i++) {
      state.records.single.preferences.write('count', i);
      saves.add(store.save(state));
    }
    expect(await Future.wait(saves), everyElement(isTrue));
    final loaded = await ExtensionStore(directory: folder.path).load();
    expect(loaded.records.single.preferences.read('count'), 19);
  });

  test('a burst while the file is being written encodes only the first and last states', () async {
    final store = ExtensionStore(directory: folder.path);
    final records = _CountingRecords(filled().records);
    final state = ExtensionState(records: records);
    final preferences = records.single.preferences;
    final saved = <Future<bool>>[];
    for (var i = 0; i < 64; i++) {
      preferences.write('count', i);
      saved.add(store.save(state));
    }
    expect(await Future.wait(saved), everyElement(isTrue));
    expect(records.snapshots, 2);
    final reopened = await ExtensionStore(directory: folder.path).load();
    expect(reopened.records.single.preferences.read('count'), 63);
  });

  test('a damaged file is kept aside and damaged entries are dropped', () async {
    file().writeAsStringSync('{"format": 1, "packages": [');
    expect((await ExtensionStore(directory: folder.path).load()).records, isEmpty);
    expect([file().existsSync(), File('${file().path}.corrupt').existsSync()], [false, true]);
    final good = filled().records.single.toJson();
    file().writeAsStringSync(jsonEncode({
      'format': 1,
      'packages': [
        4,
        {'id': 'a'},
        {...good, 'granted': ['map.create', 'files.write', 'map.edit'], 'shortcuts': 3, 'preferences': {'package': {'big': 'x' * 5000}}},
        good,
      ],
      'choices': {'slot': 'text'},
    }));
    final state = await ExtensionStore(directory: folder.path).load();
    expect(state.records.single.granted, {ExtensionPermission.createMap});
    expect(state.records.single.preferences.read('big'), isNull);
    expect(state.choices, isEmpty);
  });

  test('a file from a newer version is left as it is', () async {
    file().writeAsStringSync('{"format": 2}');
    final store = ExtensionStore(directory: folder.path);
    expect((await store.load()).records, isEmpty);
    expect(await store.save(filled()), isFalse);
    expect(file().readAsStringSync(), '{"format": 2}');
  });

  test('the byte budget counts JSON escapes, UTF-8 and surrogate pairs', () {
    final value = {
      'a"\\': [null, false, 1234, -2.25, true],
      '旅': ['\u0000\t\r\n\b\f', '🌍', '\uD800', '\uDC00'],
    };
    expect(jsonBytes(value), utf8.encode(jsonEncode(value)).length);
  });

  test('preference growth counts package and canvas data before replacing any value', () {
    final table = PreferenceTable();
    final block = '\u0001' * 4096;
    for (var i = 0; i < 10; i++) {
      expect(table.write('item', block, canvas: '$i'), isTrue);
      expect(table.bytes, utf8.encode(jsonEncode(table.toJson())).length);
    }
    expect(table.write('layout', 'vertical'), isTrue);
    expect(table.write('layout', block), isFalse);
    expect(table.read('layout'), 'vertical');
    expect(table.write('extra', block, canvas: '10'), isFalse);
    expect(table.read('item', canvas: '0'), block);
    expect(table.write('item', null, canvas: '0'), isTrue);
    expect(table.write('layout', block), isTrue);
    expect(table.bytes, utf8.encode(jsonEncode(table.toJson())).length);
  });

  test('legacy preferences above the growth limit survive load, save and shrinking', () async {
    final legacy = filled().toJson();
    final record = (legacy['packages']! as List).single as Map;
    final values = {for (var i = 0; i < 32; i++) '$i': '文' * 4096};
    record['preferences'] = {'package': values, 'canvases': {}};
    file().writeAsStringSync(jsonEncode(legacy));
    final store = ExtensionStore(directory: folder.path);
    final state = await store.load();
    final table = state.records.single.preferences;
    expect(table.write('more', 1), isFalse);
    expect(table.write('1', 'short'), isTrue);
    expect(await store.save(state), isTrue);
    final restored = (await store.load()).records.single.preferences;
    expect(restored.read('1'), 'short');
    expect(restored.read('31'), values['31']);
  });

  test('oversized extensions file is neither parsed as corrupt nor overwritten', () async {
    final contents = ' ' * (4 * 1024 * 1024 + 1);
    file().writeAsStringSync(contents);
    final store = ExtensionStore(directory: folder.path);
    expect((await store.load()).records, isEmpty);
    expect(store.writable, isFalse);
    expect(await store.save(filled()), isFalse);
    expect(file().readAsStringSync(), contents);
    expect(File('${file().path}.corrupt').existsSync(), isFalse);
  });

  test('file budget rejects preference growth across packages and keeps the last good save', () async {
    final state = filled();
    final store = ExtensionStore(directory: folder.path);
    expect(await store.save(state), isTrue);
    final before = file().readAsStringSync();
    for (var i = 0; i < 18; i++) {
      final record = filled().records.single;
      state.records.add(record);
      for (var j = 0; j < 60; j++) {
        expect(record.preferences.write('$j', 'x' * 4096), isTrue);
      }
    }
    final preferences = state.records.first.preferences;
    expect(preferences.write('layout', 'horizontal', fits: state.fits), isFalse);
    expect(preferences.read('layout'), 'vertical');
    expect(await store.save(state), isFalse);
    expect(file().readAsStringSync(), before);
    state.records.removeRange(1, state.records.length);
    expect(await store.save(state), isTrue);
  });

  test('settings for the oldest canvas make room for new ones', () {
    final table = PreferenceTable();
    for (var i = 0; i < 257; i++) {
      table.write('layout', 'vertical', canvas: '$i');
    }
    expect([table.read('layout', canvas: '0'), table.read('layout', canvas: '256')], [null, 'vertical']);
  });
}
