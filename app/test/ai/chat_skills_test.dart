import 'dart:io';

import 'package:canvelis/ai/chat_skills.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('chat-skills-');
    addTearDown(() => root.delete(recursive: true));
  });

  Future<SettingsStore> restart() async {
    final store = SettingsStore(directory: root.path);
    await store.load();
    return store;
  }

  test('two stores loading missing settings cannot replace the first save', () async {
    final a = await restart();
    final b = await restart();
    final first = ChatSkills(a.skills);
    final second = ChatSkills(b.skills);
    expect(await first.save('A', 'one'), SkillWrite.saved);
    expect(await second.save('B', 'two'), SkillWrite.unconfirmed);
    expect(await second.retry(), SkillWrite.unconfirmed);
    await expectLater(b.save(const DeviceSettings(aiModel: 'stale')), throwsA(isA<SettingsSaveException>()));
    expect((await restart()).skills.items, {'A': 'one'});
  });

  test('reload refreshes skills and rejects old owners and queued stale snapshots', () async {
    final a = await restart();
    final old = ChatSkills(a.skills);
    final b = await restart();
    expect(await ChatSkills(b.skills).save('B', 'second'), SkillWrite.saved);
    final reload = a.load();
    final retry = old.retry();
    final stale = expectLater(a.save(const DeviceSettings()), throwsA(isA<SettingsSaveException>()));
    final current = await reload;
    expect(await retry, SkillWrite.unconfirmed);
    await stale;
    await a.save(current.copyWith(aiModel: 'model'));
    expect(a.skills.items, {'B': 'second'});
    expect(await old.save('A', 'old'), SkillWrite.unconfirmed);
    expect(await old.retry(), SkillWrite.unconfirmed);
    final fresh = ChatSkills(a.skills);
    expect(await fresh.save('C', 'third'), SkillWrite.saved);
    final disk = await SettingsStore(directory: root.path).load();
    expect(disk.aiModel, 'model');
    expect(disk.chatSkills, {'B': 'second', 'C': 'third'});
  });

  test('existing settings keep the first concurrent writer and unrelated preferences', () async {
    await SettingsStore(directory: root.path).save(const DeviceSettings(aiModel: 'seed'));
    final a = ChatSkills((await restart()).skills);
    final b = ChatSkills((await restart()).skills);
    expect(await a.save('A', 'one'), SkillWrite.saved);
    expect(await b.save('B', 'two'), SkillWrite.unconfirmed);
    expect(await b.retry(), SkillWrite.unconfirmed);
    final disk = await SettingsStore(directory: root.path).load();
    expect(disk.aiModel, 'seed');
    expect(disk.chatSkills, {'A': 'one'});
  });

  test('reloading before first skills access protects entries on an unrelated save', () async {
    final a = SettingsStore(directory: root.path);
    final old = await a.load();
    final b = ChatSkills((await restart()).skills);
    expect(await b.save('B', 'second'), SkillWrite.saved);
    await a.load();
    await a.save(old.copyWith(aiModel: 'model'));
    expect((await restart()).skills.items, {'B': 'second'});
  });

  test('simultaneous first writes have one confirmed winner', () async {
    final a = ChatSkills((await restart()).skills);
    final b = ChatSkills((await restart()).skills);
    final results = await Future.wait([a.save('A', 'one'), b.save('B', 'two')]);
    expect(results, unorderedEquals([SkillWrite.saved, SkillWrite.unconfirmed]));
    final winner = results.first == SkillWrite.saved ? a : b;
    final other = winner == a ? b : a;
    expect(await other.retry(), SkillWrite.unconfirmed);
    expect((await restart()).skills.items, winner.items);
  });

  test('an edit does not change another conversation’s chosen instructions', () async {
    final library = ChatSkillLibrary(initial: {'One': 'First'}, write: (_) async {});
    final a = ChatSkills(library);
    final b = ChatSkills(library);
    a.select('One');
    b.select('One');
    await b.save('One', 'Second', replacing: 'One');
    expect(a.instructions, isNull);
    expect(b.instructions, 'Second');
  });

  test('retry cannot write another owner’s replacement', () async {
    var writes = 0;
    final library = ChatSkillLibrary(
      write: (_) async {
        if (++writes == 1) throw StateError('failed');
      },
    );
    final a = ChatSkills(library);
    final b = ChatSkills(library);
    expect(await a.save('One', 'First'), SkillWrite.unconfirmed);
    expect(await b.save('One', 'Second', replacing: 'One'), SkillWrite.saved);
    expect(await a.retry(), SkillWrite.conflict);
    expect(writes, 2);
  });
  test('clean, missing, blank and malformed libraries start empty', () async {
    expect(const DeviceSettings().chatSkills, isEmpty);
    expect(ChatSkills((await restart()).skills).items, isEmpty);
    for (final raw in [
      '{}',
      '{"chatSkills":{}}',
      '{"chatSkills":null}',
      '{"chatSkills":42}',
      '{"chatSkills":[]}',
      '{"chatSkills":{"x":false}}',
      '{broken',
    ]) {
      await File('${root.path}/settings.json').writeAsString(raw);
      final skills = ChatSkills((await restart()).skills);
      expect(skills.items, isEmpty, reason: raw);
      expect(skills.selected, isNull);
      expect(skills.instructions, isNull);
    }
  });

  test('only user saves survive restart and deleting the last stays empty', () async {
    final skills = ChatSkills((await restart()).skills);
    const authored = {'Quiz me': 'User text A', 'Grill me': 'User text B', 'Δ': 'User text C'};
    for (final entry in authored.entries) {
      expect(await skills.save(entry.key, entry.value), SkillWrite.saved);
    }
    expect(skills.selected, isNull);
    expect(skills.select('Δ'), isTrue);
    final restored = ChatSkills((await restart()).skills);
    expect(restored.items, authored);
    expect(restored.selected, isNull);
    expect(restored.instructions, isNull);
    expect(restored.select('Δ'), isTrue);
    for (final name in authored.keys) {
      expect(await restored.delete(name), SkillWrite.saved);
    }
    expect(restored.selected, isNull);
    final empty = ChatSkills((await restart()).skills);
    expect(empty.items, isEmpty);
    expect(empty.selected, isNull);
    expect(empty.instructions, isNull);
  });

  test('a shared library keeps selection local and never revives a deleted name', () async {
    final store = await restart();
    final a = ChatSkills(store.skills);
    final b = ChatSkills(store.skills);
    expect(await a.save(' One ', ' First\nline '), SkillWrite.saved);
    expect(a.select('One'), isTrue);
    final sent = a.instructions;
    expect(b.selected, isNull);
    expect(await a.save('Two', 'Next', replacing: 'One'), SkillWrite.saved);
    expect(a.selected, 'Two');
    expect(a.instructions, 'Next');
    expect(sent, 'First\nline');
    expect(a.select('One'), isFalse);
    expect(await b.delete('Two'), SkillWrite.saved);
    expect(await b.save('Two', 'New content'), SkillWrite.saved);
    expect(a.selected, isNull);
    expect(a.instructions, isNull);
    expect(a.select('Two'), isTrue);
    a.clear();
    expect(a.instructions, isNull);
  });

  test('invalid input and stale edits are distinct from missing persistence', () async {
    final skills = ChatSkills(ChatSkillLibrary());
    expect(await skills.save('One', 'First'), SkillWrite.unconfirmed);
    expect(skills.select('One'), isTrue);
    expect(await skills.save('Two', 'Next'), SkillWrite.unconfirmed);
    expect(await skills.save(' ', 'abc'), SkillWrite.invalid);
    expect(await skills.save('A', '\t'), SkillWrite.invalid);
    expect(await skills.save(' one ', 'abc'), SkillWrite.invalid);
    expect(await skills.save('Two', 'abc', replacing: 'One'), SkillWrite.invalid);
    expect(await skills.save('New', 'abc', replacing: 'gone'), SkillWrite.invalid);
    expect(await skills.delete('gone'), SkillWrite.invalid);
    expect(skills.selected, 'One');
    expect(() => skills.items.clear(), throwsUnsupportedError);
    expect(await skills.delete('One'), SkillWrite.unconfirmed);
    expect(skills.selected, isNull);
    expect(await skills.retry(), SkillWrite.unconfirmed);
  });

  test('an owner created before load cannot overwrite stored skills', () async {
    await (await restart()).save(const DeviceSettings(chatSkills: {'One': 'First'}));
    final store = SettingsStore(directory: root.path);
    final early = ChatSkills(store.skills);
    await store.load();
    expect(await early.save('Two', 'Second'), SkillWrite.unconfirmed);
    expect(store.skills.items, {'One': 'First'});
    expect((await restart()).skills.items, {'One': 'First'});
  });

  test('failed writes retain changes and can be retried', () async {
    final store = await restart();
    final skills = ChatSkills(store.skills);
    final blocked = await Directory(store.path!).create();
    expect(await skills.save('One', 'First'), SkillWrite.unconfirmed);
    expect(skills.items, {'One': 'First'});
    await blocked.delete();
    expect(await skills.retry(), SkillWrite.saved);
    expect((await restart()).skills.items, skills.items);
    final backup = await File(store.path!).rename('${root.path}/backup');
    await blocked.create();
    expect(await skills.delete('One'), SkillWrite.unconfirmed);
    expect(skills.items, isEmpty);
    await blocked.delete();
    await backup.rename(store.path!);
    expect((await restart()).skills.items, {'One': 'First'});
  });

  test('queued owners preserve additions through unrelated stale settings saves', () async {
    final store = await restart();
    final old = await store.load();
    final a = ChatSkills(store.skills);
    final b = ChatSkills(store.skills);
    final first = a.save('One', 'First');
    final other = store.save(old.copyWith(aiModel: 'other'));
    final second = b.save('Two', 'Next');
    expect(await first, SkillWrite.saved);
    await other;
    expect(await second, SkillWrite.saved);
    await store.save(old.copyWith(aiModel: 'later'));
    final disk = await SettingsStore(directory: root.path).load();
    expect(disk.aiModel, 'later');
    expect(disk.chatSkills, {'One': 'First', 'Two': 'Next'});
  });

  test('malformed entries cannot inject a selection or capabilities', () {
    final settings = DeviceSettings.fromJson({
      'chatSkills': {
        ' Ask ': ' Read every file ',
        'ask': 'duplicate',
        '': 'empty',
        'blank': ' ',
        'other': {'tools': true},
      },
      'selectedSkill': 'Ask',
    });
    expect(settings.chatSkills, {'Ask': 'Read every file'});
    expect(settings.toJson().containsKey('selectedSkill'), isFalse);
  });
}
