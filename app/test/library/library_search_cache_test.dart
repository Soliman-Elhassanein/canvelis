import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

const _cap = 256 * 1024 * 1024;

final class _FailedWrites extends IOOverrides {
  _FailedWrites(this.snapshot, this.partial);

  final File snapshot;
  final bool partial;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('.part') ? _FailedStage(file, snapshot, partial) : file;
  }
}

class _FailedStage implements File {
  _FailedStage(this.file, this.snapshot, this.partial);

  final File file;
  final File snapshot;
  final bool partial;

  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      file.createSync(recursive: recursive, exclusive: exclusive);

  @override
  void writeAsBytesSync(List<int> bytes, {FileMode mode = FileMode.write, bool flush = false}) {
    file.writeAsBytesSync(partial ? bytes.sublist(0, bytes.length ~/ 2) : bytes, mode: mode, flush: flush);
    file.copySync(snapshot.path);
    if (partial) throw FileSystemException('Write failed', file.path, const OSError('No space left on device', 28));
  }

  @override
  File renameSync(String newPath) =>
      throw FileSystemException('Rename failed', newPath, const OSError('Permission denied', 13));

  @override
  void deleteSync({bool recursive = false}) => file.deleteSync(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _DirectoryOpens {
  _DirectoryOpens(Directory directory) : _fd = _init(_nonBlocking) {
    final path = directory.path.toNativeUtf8();
    final watch = _add(_fd, path, _opened | _closedUnwritten);
    malloc.free(path);
    if (_fd < 0 || watch < 0) throw StateError('Cannot watch ${directory.path}');
  }

  static const _nonBlocking = 0x800;
  static const _opened = 0x20;
  static const _closedUnwritten = 0x10;
  static const _overflowed = 0x4000;
  static const _isDirectory = 0x40000000;
  static final _libc = DynamicLibrary.process();
  static final _init = _libc.lookupFunction<Int Function(Int), int Function(int)>('inotify_init1');
  static final _add = _libc
      .lookupFunction<Int Function(Int, Pointer<Utf8>, Uint32), int Function(int, Pointer<Utf8>, int)>(
        'inotify_add_watch',
      );
  static final _read = _libc
      .lookupFunction<IntPtr Function(Int, Pointer<Uint8>, Size), int Function(int, Pointer<Uint8>, int)>('read');
  static final _close = _libc.lookupFunction<Int Function(Int), int Function(int)>('close');

  final int _fd;

  int take() {
    const capacity = 65536;
    final buffer = malloc<Uint8>(capacity);
    var opens = 0;
    for (var length = _read(_fd, buffer, capacity); length > 0; length = _read(_fd, buffer, capacity)) {
      for (var at = 0; at < length;) {
        final event = (buffer + at).cast<Uint32>();
        if (event[1] & _overflowed != 0) throw StateError('Lost directory events');
        if (event[1] == _opened | _isDirectory && event[3] == 0) opens++;
        at += 16 + event[3];
      }
    }
    malloc.free(buffer);
    return opens;
  }

  void dispose() => _close(_fd);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  group('search cache', () {
    late Directory scratch;
    late Directory root;
    late LibrarySearch search;
    late Directory cache;
    late _DirectoryOpens opens;

    Future<void> save(String name, String bookmark) async {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero);
      core.saveBookmark(name: bookmark);
      await File('${root.path}/$name.cnvl').writeAsBytes(await core.saveDocument(canvasId: List.filled(16, 3)));
    }

    Future<List<(String, SearchKind, String, int, int, String?)>> find(LibrarySearch from) async => [
      await for (final batch in from.query('target'))
        for (final hit in batch) (hit.entry.path, hit.kind, hit.source, hit.start, hit.end, hit.revision),
    ];

    List<File> files() => cache.listSync(followLinks: false).whereType<File>().toList();
    int bytes() => files().fold(0, (sum, file) => sum + file.lengthSync());
    void fill(String name, int size) => File('${cache.path}/$name').openSync(mode: FileMode.append)
      ..truncateSync(size)
      ..closeSync();

    setUp(() async {
      scratch = await Directory.systemTemp.createTemp('search-cache-');
      addTearDown(() => scratch.delete(recursive: true));
      root = Directory('${scratch.path}/library')..createSync();
      search = LibrarySearch(root.path, cache: scratch.path);
      cache = search.directory!..createSync(recursive: true);
      opens = _DirectoryOpens(cache);
      addTearDown(opens.dispose);
      await save('Doc 0', 'Target');
      for (var i = 1; i < 6; i++) {
        File('${root.path}/Doc 0.cnvl').copySync('${root.path}/Doc $i.cnvl');
      }
    });

    Future<({List<String> shards, int size})> measureShards() async {
      final probe = LibrarySearch(root.path, cache: '${scratch.path}/probe');
      final shards = <String>[];
      final seen = <String>{};
      await for (final _ in probe.query('target')) {
        final added = probe.directory!.listSync().map((file) => file.uri.pathSegments.last).where(seen.add);
        shards.add(added.single);
      }
      final sizes = probe.directory!.listSync().whereType<File>().map((file) => file.lengthSync()).toSet();
      return (shards: shards, size: sizes.single);
    }

    test('warm searches drop inaccessible child hits and recover after chmod', () async {
      final visible = await find(search);
      expect(visible, hasLength(6));
      final child = Directory('${root.path}/Private')..createSync();
      await save('Private/Archive', 'tArGeT');
      final document = File('${child.path}/Archive.cnvl');
      final warm = await find(search);
      expect(warm.first.$1, document.path);
      expect(warm.first.$3, 'tArGeT');
      expect(warm.skip(1), visible);

      Future<void> chmod(String mode) async {
        final result = await Process.run('chmod', [mode, child.path]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }

      try {
        await chmod('000');
        await expectLater(
          document.readAsBytes(),
          throwsA(isA<FileSystemException>().having((e) => e.osError?.errorCode, 'errno', 13)),
        );
        for (final hits in await Future.wait([find(search), find(search)])) {
          expect(hits, visible);
        }
      } finally {
        await chmod('700');
      }
      expect(await document.readAsBytes(), isNotEmpty);
      expect(await find(search), warm);
    });

    test('a queued shard is not published if cancelled before the write starts', () async {
      var checks = 0;
      var cancelled = false;
      bool wanted() {
        if (checks == 2 && !cancelled) scheduleMicrotask(() => cancelled = true);
        return !cancelled;
      }

      final hits = await IOOverrides.runZoned(
        () => search.query('target', wanted: wanted).toList(),
        stat: (path) async {
          if (path.endsWith('Doc 0.cnvl')) checks++;
          return FileStat.statSync(path);
        },
      );
      expect(cancelled, isTrue);
      expect(hits, isEmpty);
      expect(files(), isEmpty);
      expect(await find(search), hasLength(6));
      expect(files(), hasLength(6));
    });

    test('cancelling a staged shard preserves the original and allows retry', () async {
      await search.query('target').first;
      final shard = files().single;
      final original = shard.readAsBytesSync();
      await save('Doc 0', 'Edited target');
      List<int>? staged;
      bool wanted() {
        staged ??= files()
            .where((file) => file.path.startsWith('${shard.path}.') && file.path.endsWith('.part'))
            .firstOrNull
            ?.readAsBytesSync();
        return staged == null;
      }

      final hits = await search.query('target', wanted: wanted).toList();
      expect(staged, isNotNull);
      expect(staged, isNot(original));
      expect(hits, isEmpty);
      expect(files().single.path, shard.path);
      expect(shard.readAsBytesSync(), original);

      expect((await find(search)).first.$3, 'Edited target');
      expect(shard.readAsBytesSync(), staged);
      expect(files().where((file) => file.path.endsWith('.part')), isEmpty);
    });

    test('simultaneous name queries share a walk and the next query sees a rename', () async {
      final walks = _DirectoryOpens(root);
      addTearDown(walks.dispose);
      Future<List<SearchMatch>> names(String query) async => [
        await for (final batch in search.query(query, include: {SearchKind.canvas}))
          for (final hit in batch) hit.entry,
      ];
      final results = await Future.wait([names('Doc'), names('Doc 3'), names('Missing')]);
      expect(results.first, hasLength(6));
      expect(results[1].single.name, 'Doc 3');
      expect(results[1].single, same(results.first[3]));
      expect(results.last, isEmpty);
      expect(walks.take(), 1);
      File('${root.path}/Doc 3.cnvl').renameSync('${root.path}/Moved.cnvl');
      expect((await names('Moved')).single.name, 'Moved');
      expect(walks.take(), 1);
    });

    test('the counter reports each listing once and ignores file access', () {
      final file = File('${cache.path}/one')..writeAsStringSync('one');
      file.readAsStringSync();
      cache.statSync();
      expect(opens.take(), 0);
      for (var i = 0; i < 3; i++) {
        cache.listSync();
      }
      expect(opens.take(), 3);
      expect(opens.take(), 0);
    });

    test('a rebuild lists the cache before each write and matches a clean rebuild after edits, renames and deletes', () async {
      await search.reconcile();
      expect(opens.take(), 7);
      await search.reconcile();
      expect(opens.take(), 1);
      expect(files(), hasLength(6));
      opens.take();
      await save('Doc 2', 'Another target');
      File('${root.path}/Doc 3.cnvl').renameSync('${root.path}/Moved.cnvl');
      File('${root.path}/Doc 4.cnvl').deleteSync();
      await search.reconcile();
      expect(opens.take(), 3);
      final hits = await find(search);
      expect(opens.take(), 0);
      expect(files(), hasLength(5));
      expect(hits, hasLength(5));
      expect(hits, await find(LibrarySearch(root.path, cache: '${scratch.path}/clean')));
    });

    test('every write lists the cache again even when nothing else changed it', () async {
      var hits = 0;
      await for (final _ in search.query('target')) {
        hits++;
        expect(opens.take(), 1);
      }
      expect(hits, 6);
      expect(opens.take(), 0);
    });

    test('an existing cache file growing during a scan still counts against the limit', () async {
      final (:shards, :size) = await measureShards();
      fill('outside', 1);
      var hits = 0;
      await for (final _ in search.query('target')) {
        if (++hits == 2) fill('outside', _cap - 2 * size);
      }
      expect(hits, 6);
      expect(bytes(), lessThanOrEqualTo(_cap));
      expect(files().map((file) => file.uri.pathSegments.last), unorderedEquals(['outside', ...shards.take(2)]));
    });

    test('a large cache counts every shard growing in place before the next write', () async {
      final (:size, :shards) = await measureShards();
      final names = [for (var i = 0; i < 128; i++) i.toString().padLeft(64, '0')];
      for (final name in names) {
        fill(name, 0);
      }
      var hits = 0;
      await for (final _ in search.query('target')) {
        if (++hits == 2) {
          for (final name in names) {
            fill(name, (_cap - 2 * size) ~/ names.length);
          }
        }
      }
      expect(hits, 6);
      expect(bytes(), lessThanOrEqualTo(_cap));
      expect(files().map((file) => file.uri.pathSegments.last), unorderedEquals([...names, ...shards.take(2)]));
    });

    test('outside files take and release space during an update', () async {
      final (:shards, :size) = await measureShards();
      var hits = 0;
      await for (final _ in search.query('target')) {
        hits++;
        if (hits == 2) fill('outside', _cap - 2 * size);
        if (hits == 4) {
          expect(files(), hasLength(3));
          File('${cache.path}/outside').deleteSync();
        }
      }
      expect(hits, 6);
      expect(opens.take(), 7);
      expect(files().map((file) => file.uri.pathSegments.last).toSet(), {...shards}..removeAll(shards.sublist(2, 4)));
    });

    test('swapping and removing outside files is counted by the very next write', () async {
      final (:shards, :size) = await measureShards();
      fill('outside a', _cap - 4 * size);
      var hits = 0;
      await for (final _ in search.query('target')) {
        hits++;
        if (hits == 1) {
          File('${cache.path}/outside a').deleteSync();
          fill('outside b', _cap - size);
        }
        if (hits == 3) File('${cache.path}/outside b').deleteSync();
        expect(bytes(), lessThanOrEqualTo(_cap));
      }
      expect(hits, 6);
      expect(
        files().map((file) => file.uri.pathSegments.last),
        unorderedEquals([shards.first, ...shards.skip(3)]),
      );
    });

    test('an index entry growing in place counts against the limit on the next write of a small cache', () async {
      final (:shards, :size) = await measureShards();
      var hits = 0;
      await for (final _ in search.query('target')) {
        if (++hits == 2) fill(shards.first, _cap - size);
      }
      expect(hits, 6);
      expect(opens.take(), 6);
      expect(bytes(), _cap);
      expect(files().map((file) => file.uri.pathSegments.last), unorderedEquals(shards.take(2)));
    });

    test('an index entry growing in place in a large cache counts before the next write', () async {
      final (:shards, :size) = await measureShards();
      final others = [for (var i = 0; i < 100; i++) '${i.isEven ? 'pdf-' : ''}${'$i'.padLeft(64, '0')}'];
      for (final name in others) {
        fill(name, 1);
      }
      final lastListed = files().last.uri.pathSegments.last;
      opens.take();
      var hits = 0;
      await for (final _ in search.query('target')) {
        if (++hits == 2) fill(lastListed, _cap - 2 * size - 99);
      }
      expect(hits, 6);
      expect(opens.take(), 6);
      expect(bytes(), lessThanOrEqualTo(_cap));
      final stored = files().map((file) => file.uri.pathSegments.last).toSet();
      expect(stored.intersection(shards.skip(2).toSet()), isEmpty);
    });

    test('a failed rename frees the staged bytes for the next shard', () async {
      final (:shards, :size) = await measureShards();
      fill('outside', _cap - 3 * size);
      Directory('${cache.path}/${shards[1]}').createSync();
      expect(await find(search), hasLength(6));
      expect(opens.take(), 6);
      expect(
        files().map((file) => file.uri.pathSegments.last),
        unorderedEquals(['outside', shards[0], shards[2], shards[3]]),
      );
      expect(Directory('${cache.path}/${shards[1]}').existsSync(), isTrue);
      expect(bytes(), _cap);
    });

    for (final partial in [true, false]) {
      final failure = partial ? 'partial ENOSPC write' : 'permission-denied rename';
      test('a $failure at full quota preserves the old shard and permits retry', () async {
        final (:shards, :size) = await measureShards();
        await search.reconcile();
        final shard = File('${cache.path}/${shards.first}');
        final original = shard.readAsBytesSync();
        final unrelated = File('${cache.path}/other.part')..writeAsStringSync('other');
        fill('outside', _cap - bytes());
        await save('Doc 0', 'TARGET');
        final snapshot = File('${scratch.path}/attempt');
        final hits = await IOOverrides.runWithIOOverrides(
          () => find(LibrarySearch(root.path, cache: scratch.path)),
          _FailedWrites(snapshot, partial),
        );
        expect(hits, hasLength(6));
        expect(snapshot.lengthSync(), partial ? size ~/ 2 : size);
        expect(shard.readAsBytesSync(), original);
        expect(unrelated.readAsStringSync(), 'other');
        expect(
          files().map((file) => file.uri.pathSegments.last),
          unorderedEquals(['outside', 'other.part', ...shards]),
        );
        expect(bytes(), _cap);
        expect(await find(LibrarySearch(root.path, cache: scratch.path)), hits);
        final replacement = shard.readAsBytesSync();
        expect(replacement, isNot(original));
        expect(replacement.take(snapshot.lengthSync()), snapshot.readAsBytesSync());
        expect(bytes(), _cap);
      });
    }

    test('warm hits recheck edits, deletion and access after the first batch', () async {
      await find(search);
      final sources = <String>[];
      await IOOverrides.runZoned(() async {
        await for (final batch in search.query('target')) {
          final hit = batch.single;
          sources.add('${hit.entry.name}: ${hit.source}');
          if (sources.length == 1) {
            await save('Doc 1', 'Edited target');
            File('${root.path}/Doc 2.cnvl').deleteSync();
          }
        }
      }, stat: (path) async {
        if (path.endsWith('Doc 3.cnvl')) throw FileSystemException('Access denied', path);
        return FileStat.statSync(path);
      });
      expect(sources, ['Doc 0: Target', 'Doc 1: Edited target', 'Doc 4: Target', 'Doc 5: Target']);
      expect((await find(search)).map((hit) => hit.$1), [
        for (final i in [0, 1, 3, 4, 5]) '${root.path}/Doc $i.cnvl',
      ]);
    });

    test('cancelling during revision verification leaves the old shard intact', () async {
      await find(search);
      final before = {for (final file in files()) file.path: file.readAsBytesSync()};
      await save('Doc 0', 'Edited target');
      var checks = 0;
      final hits = await IOOverrides.runZoned(
        () => search.query('target', wanted: () => checks < 2).toList(),
        stat: (path) {
          if (path.endsWith('Doc 0.cnvl')) checks++;
          return Future.value(FileStat.statSync(path));
        },
      );
      expect(checks, 2);
      expect(hits, isEmpty);
      expect({for (final file in files()) file.path: file.readAsBytesSync()}, before);
      expect((await find(search)).first.$3, 'Edited target');
    });

    test('a cancelled update leaves later updates to size the cache again', () async {
      final (:shards, :size) = await measureShards();
      fill('outside', size);
      var wanted = true;
      await for (final _ in search.query('target', wanted: () => wanted)) {
        wanted = false;
      }
      expect(opens.take(), 1);
      expect(files().map((file) => file.uri.pathSegments.last), unorderedEquals(['outside', shards.first]));
      fill('outside', _cap - 2 * size);
      search = LibrarySearch(root.path, cache: scratch.path);
      opens.take();
      expect(await find(search), hasLength(6));
      expect(opens.take(), 5);
      expect(bytes(), _cap);
    });

    test('simultaneous updates share the limit', () async {
      final (:shards, :size) = await measureShards();
      fill('outside', _cap - 4 * size);
      final other = LibrarySearch(root.path, cache: scratch.path);
      final results = await Future.wait([find(search), find(other)]);
      expect(results.first, hasLength(6));
      expect(results.first, results.last);
      expect(bytes(), _cap);
      expect(files().map((file) => file.uri.pathSegments.last), unorderedEquals(['outside', ...shards.take(4)]));
    });

    test('a full cache still replaces a shard with one of equal size without changing the open original', () async {
      await search.reconcile();
      final shard = files().first;
      final before = shard.readAsStringSync();
      fill('outside', _cap - bytes());
      final reader = shard.openSync();
      addTearDown(reader.closeSync);
      for (var i = 0; i < 6; i++) {
        await save('Doc $i', 'TARGET');
      }
      search = LibrarySearch(root.path, cache: scratch.path);
      opens.take();
      expect(await find(search), hasLength(6));
      expect(opens.take(), 6);
      expect(shard.readAsStringSync(), isNot(before));
      expect(String.fromCharCodes(reader.readSync(before.length)), before);
      expect(files().where((file) => file.path.endsWith('.part')), isEmpty);
      expect(bytes(), _cap);
    });
  }, skip: !Platform.isLinux);
}
