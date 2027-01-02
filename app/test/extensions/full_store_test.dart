import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/extensions/chords.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/json_size.dart';
import 'package:canvelis/extensions/settings.dart';
import 'package:canvelis/extensions/store.dart';
import 'package:canvelis/kit/dialog.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';

const _command = ExtensionCommand(id: 'one', title: 'One', shortcut: 'f8');
const _read = ExtensionPermission.readMap;
const _create = ExtensionPermission.createMap;

class _DiskStore extends ExtensionStore {
  _DiskStore(String directory) : super(directory: directory);

  late Future<bool> saved;

  @override
  Future<bool> save(ExtensionState state) => saved = super.save(state);
}

class _PausedFile extends Fake implements File {
  _PausedFile(this.file);

  final File file;
  final ready = Completer<void>();
  final release = Completer<void>();

  @override
  Future<File> writeAsBytes(List<int> bytes, {FileMode mode = FileMode.write, bool flush = false}) =>
      file.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  Future<File> rename(String newPath) async {
    if (!ready.isCompleted) {
      ready.complete();
      await release.future;
    }
    return file.rename(newPath);
  }
}

class _WidgetDiskStore extends _DiskStore {
  _WidgetDiskStore(super.directory, this.temporary);

  final _PausedFile temporary;
  final _io = Zone.current;

  @override
  Future<bool> save(ExtensionState state) => _io.run(() => IOOverrides.runZoned(
    () => super.save(state),
    createFile: (path) => path == temporary.file.path ? temporary : _io.run(() => File(path)),
  ));
}

class _DelayedStore extends MemoryExtensionStore {
  _DelayedStore(super.saved);

  final release = Completer<void>();
  bool waiting = false;

  @override
  Future<bool> save(ExtensionState state) async {
    waiting = true;
    await release.future;
    return super.save(state);
  }
}

void main() {
  late Directory directory;
  late File file;
  late FakeRuntime runtime;
  late _DiskStore disk;
  late ExtensionHost host;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('canvelis-limit');
    file = File('${directory.path}/extensions.json');
    runtime = FakeRuntime({
      for (var i = 0; i <= 16; i++)
        '/tools$i': FakePackage(
          id: 'study.tools$i',
          permissions: const {_read, _create},
          contributions: const ExtensionContributions(commands: [_command]),
        ),
    });
    disk = _DiskStore(directory.path);
    host = ExtensionHost(runtime: runtime, store: disk);
  });

  tearDown(() {
    host.dispose();
    directory.deleteSync(recursive: true);
  });

  ExtensionState fill({int spare = 0, void Function(ExtensionRecord)? prepare}) {
    final state = ExtensionState(records: [
      for (var i = 0; i < 16; i++)
        ExtensionRecord(
          id: 'study.tools$i',
          folder: '/tools$i',
          name: 'Study Tools',
          version: '1.0.0',
          digest: 'one',
          requested: {_read, _create},
          enabled: i < 2,
          granted: {_read},
          denied: {_create},
          preferences: PreferenceTable({for (var j = 0; j < 63; j++) 'k$j': 'x' * 4096, 'pad': ''}),
        ),
    ]);
    prepare?.call(state.records.first);
    final remaining = extensionFileLimit - spare - jsonBytes(state.toJson());
    for (var i = 0; i < state.records.length; i++) {
      final size = remaining ~/ 16 + (i < remaining % 16 ? 1 : 0);
      expect(state.records[i].preferences.write('pad', 'p' * size), isTrue);
    }
    file.writeAsBytesSync(utf8.encode(jsonEncode(state.toJson())));
    expect(file.lengthSync(), 4194304 - spare);
    return state;
  }

  Future<void> restart() async {
    host.dispose();
    runtime.instances.clear();
    disk = _DiskStore(directory.path);
    host = ExtensionHost(runtime: runtime, store: disk);
    await host.open();
  }

  Future<void> pumpSettings(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(
      body: SingleChildScrollView(child: ExtensionSettings(host: host, pick: () async => null, overrides: const {})),
    )));
    await tester.pumpAndSettle();
  }

  Future<void> showSettings(WidgetTester tester, ExtensionStore store) async {
    host.dispose();
    host = ExtensionHost(runtime: runtime, store: store);
    await host.open();
    await pumpSettings(tester);
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  test('partial revocation survives restart, final revocation and compact reopening', () async {
    final original = fill(prepare: (first) {
      first.granted.add(_create);
      first.denied.clear();
    });
    await host.open();
    host.decidePermissions(host.packages.first, {_read}, allow: false);
    expect(await disk.saved, isTrue);
    await restart();
    expect(host.packages.first.phase, ExtensionPhase.on);
    expect(host.packages.first.granted, {_create});
    expect(host.packages.first.undecided, isEmpty);
    host.decidePermissions(host.packages.first, {_create}, allow: false);
    host.disable(host.packages[1]);
    expect(await disk.saved, isTrue);
    final compact = (jsonDecode(file.readAsStringSync()) as Map)['packages'] as List;
    expect(compact.first, isNot(contains('granted')));
    expect(compact[1], isNot(contains('enabled')));
    await restart();
    expect(host.packages.first.phase, ExtensionPhase.on);
    expect(host.packages.first.granted, isEmpty);
    expect(host.packages.first.undecided, isEmpty);
    expect(host.packages[1].enabled, isFalse);
    host.disable(host.packages.first);
    expect(await disk.saved, isTrue);
    await restart();
    expect(runtime.instances, isEmpty);
    final restored = await disk.load();
    expect(restored.records.first.denied, {_read, _create});
    expect(restored.records.map((r) => r.preferences.toJson()), original.records.map((r) => r.preferences.toJson()));
    expect(file.lengthSync(), lessThanOrEqualTo(extensionFileLimit));
  });

  test('a longer manifest waits for space without losing grants or skipping disable', () async {
    final original = fill();
    await host.open();
    final first = host.packages.first;
    runtime.folders['/tools0']!
      ..name = 'Study Tools Extended'
      ..digest = 'version-two'
      ..permissions = {_read, _create, ExtensionPermission.editMap};
    expect(await host.refresh(first), isFalse);
    expect(first.phase, ExtensionPhase.failed);
    expect(first.problem, contains('Extension settings are full'));
    expect(first.requested, {_read, _create});
    expect(first.granted, {_read});
    host.disable(first);
    expect(await disk.saved, isTrue);
    await restart();
    final reopened = host.packages.first;
    expect(reopened.enabled, isFalse);
    expect(reopened.name, 'Study Tools');
    host.remove(host.packages.last);
    expect(await host.refresh(reopened), isTrue);
    expect(await disk.saved, isTrue);
    final record = (await disk.load()).records.first;
    expect(record.name, 'Study Tools Extended');
    expect(record.digest, 'version-two');
    expect(record.requested, {_read, _create, ExtensionPermission.editMap});
    expect(record.granted, {_read});
    expect(record.denied, {_create});
    expect(record.preferences.toJson(), original.records.first.preferences.toJson());
  });

  testWidgets('a pending successful save cannot erase a rejected shortcut conflict', (tester) async {
    final store = _DelayedStore(fill().toJson());
    await showSettings(tester, store);
    final first = host.packages.first;
    ExtensionClaim claim() => host.claims(first, const {}).single;
    final owner = claim().owner;
    final label = '${claim().title} · ${claim().owners[owner]}';
    await tap(tester, find.text(label).first);
    expect(find.byType(KitDialog), findsOneWidget);
    host.decidePermissions(host.packages.last, {_create}, allow: false);
    expect(store.waiting, isTrue);
    await tap(tester, find.descendant(of: find.byType(KitDialog), matching: find.text('Study Tools')).last);
    expect(find.byType(KitDialog), findsNothing);
    expect(host.unsaved || find.textContaining('Extension settings are full').evaluate().isNotEmpty, isTrue);
    store.release.complete();
    await tester.pumpAndSettle();
    expect(claim().owner, owner);
    expect(claim().settled, isFalse);
    expect((await store.load()).choices, isEmpty);
    expect(find.textContaining('Extension settings are full'), findsOneWidget);
    expect(host.unsaved, isFalse);
  });

  testWidgets('failed Allow on unchanged reload does not restart with old grants', (tester) async {
    final store = MemoryExtensionStore(fill(prepare: (first) => first.denied.clear()).toJson());
    await showSettings(tester, store);
    final first = host.packages.first;
    final count = runtime.instances.length;
    await tap(tester, find.text('Reload').first);
    await tap(tester, find.text('Allow'));
    expect(find.textContaining('Extension settings are full'), findsOneWidget);
    expect(runtime.instances, hasLength(count));
    expect(first.phase, ExtensionPhase.off);
    expect(first.enabled, isFalse);
    expect(first.granted, {_read});
    expect(first.undecided, {_create});
    final record = (await store.load()).records.first;
    expect(record.enabled, isFalse);
    expect(record.granted, {_read});
    expect(record.denied, isEmpty);
  });

  for (final pending in [false, true]) {
    final timing = pending ? 'pending' : 'complete';
    testWidgets('failed Allow stays disabled after disk restart with refresh $timing', (tester) async {
      late ExtensionState original;
      late _PausedFile temporary;
      await tester.runAsync(() async {
        original = fill(prepare: (first) => first.denied.clear());
        temporary = _PausedFile(File('${file.path}.tmp'));
        host.dispose();
        disk = _WidgetDiskStore(directory.path, temporary);
        host = ExtensionHost(runtime: runtime, store: disk);
        await host.open();
      });
      await pumpSettings(tester);
      await tap(tester, find.text('Reload').first);
      final refresh = disk.saved;
      await tester.runAsync(() async {
        await temporary.ready.future.timeout(const Duration(seconds: 10));
        if (!pending) {
          temporary.release.complete();
          expect(await refresh, isTrue);
        }
      });
      await tap(tester, find.text('Allow'));
      final disabled = disk.saved;
      await tester.runAsync(() async {
        if (pending) temporary.release.complete();
        expect(await disabled, isTrue);
      });
      await tester.pumpAndSettle();
      expect(identical(refresh, disabled), pending);
      expect(find.textContaining('Extension settings are full'), findsOneWidget);
      expect(runtime.instances, hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        expect(file.lengthSync(), lessThanOrEqualTo(extensionFileLimit));
        final compact = (jsonDecode(file.readAsStringSync()) as Map)['packages'] as List;
        expect(compact.first, isNot(contains('enabled')));
        await restart();
        final restored = await disk.load();
        expect(restored.records.map((r) => r.preferences.toJson()), original.records.map((r) => r.preferences.toJson()));
      });
      final first = host.packages.first;
      expect(first.id, 'study.tools0');
      expect(first.phase, ExtensionPhase.off);
      expect(first.enabled, isFalse);
      expect(first.granted, {_read});
      expect(first.undecided, {_create});
      expect(runtime.instances.single.package.id, 'study.tools1');
    });
  }

  test('the last free byte stays available for a later disable', () {
    final state = fill(spare: 1);
    final table = state.records.first.preferences;
    final pad = table.read('pad')! as String;
    expect(table.write('pad', '${pad}x', fits: state.fits), isFalse);
    expect(table.read('pad'), pad);
  });

  for (final action in ['disable', 'revoke', 'busy']) {
    test('a previously full file preserves every preference and a durable $action', () async {
      final original = fill();
      await host.open();
      final first = host.packages.first;
      final second = host.packages[1];
      if (action == 'busy') {
        final pending = disk.save(original);
        host.setShortcut(first, _command, parseChord('f9'));
        host.disable(first);
        host.decidePermissions(second, {_read}, allow: false);
        expect(identical(pending, disk.saved), isTrue);
      } else if (action == 'disable') {
        host.disable(first);
      } else {
        host.decidePermissions(second, {_read}, allow: false);
      }
      final saved = await disk.saved;
      expect(file.lengthSync(), lessThanOrEqualTo(4194304));
      final restored = await ExtensionStore(directory: directory.path).load();
      expect(restored.records.first.enabled, action == 'revoke');
      expect(restored.records[1].granted.contains(_read), action == 'disable');
      if (action != 'disable') expect(restored.records[1].denied, {_read, _create});
      expect(restored.records.first.shortcuts, isEmpty);
      expect(restored.records.map((r) => r.preferences.toJson()), original.records.map((r) => r.preferences.toJson()));
      expect(saved, isTrue);
      host.dispose();
      runtime.instances.clear();
      host = ExtensionHost(runtime: runtime, store: ExtensionStore(directory: directory.path));
      await host.open();
      expect(host.packages.first.enabled, action == 'revoke');
      expect(host.packages[1].granted.contains(_read), action == 'disable');
      expect(runtime.instances, hasLength(action == 'revoke' ? 2 : 1));
    });
  }

  test('an unrelated package that cannot fit never enters the state', () async {
    fill();
    await host.open();
    await expectLater(host.add('/tools16'), throwsA(isA<ExtensionFault>()));
    expect(host.packages, hasLength(16));
    host.disable(host.packages.first);
    expect(await disk.saved, isTrue);
    final restored = await ExtensionStore(directory: directory.path).load();
    expect(restored.records, hasLength(16));
    expect(restored.records.first.enabled, isFalse);
  });
}
