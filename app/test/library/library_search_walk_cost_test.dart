import 'dart:ffi';
import 'dart:io';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const _benchmark = bool.fromEnvironment('LIBRARY_SEARCH_BENCH');
const _documents = _benchmark ? 512 : 8;
const _rounds = _benchmark ? 40 : 2;
const _terms = ['note', 'ote', 'te'];
const _limit = 256 * 1024 * 1024;

final class _RevisionStats extends IOOverrides {
  int calls = 0;

  @override
  Future<FileStat> stat(String path) {
    if (path.endsWith('.cnvl')) calls++;
    return super.stat(path);
  }
}

class _Listings {
  _Listings(Directory directory) : fd = _init(0x800) {
    if (fd < 0) throw StateError('Cannot initialize inotify');
    addTearDown(() => _close(fd));
    final path = directory.path.toNativeUtf8();
    final watch = _watch(fd, path, _open | _closeNoWrite);
    malloc.free(path);
    if (watch < 0) throw StateError('Cannot watch ${directory.path}');
  }

  static const _open = 0x20;
  static const _closeNoWrite = 0x10;
  static const _overflow = 0x4000;
  static const _directory = 0x40000000;
  static final _libc = DynamicLibrary.process();
  static final _init = _libc.lookupFunction<Int Function(Int), int Function(int)>('inotify_init1');
  static final _watch = _libc
      .lookupFunction<Int Function(Int, Pointer<Utf8>, Uint32), int Function(int, Pointer<Utf8>, int)>(
        'inotify_add_watch',
      );
  static final _read = _libc
      .lookupFunction<IntPtr Function(Int, Pointer<Uint8>, Size), int Function(int, Pointer<Uint8>, int)>('read');
  static final _close = _libc.lookupFunction<Int Function(Int), int Function(int)>('close');

  final int fd;

  int take() => using((arena) {
    const size = 65536;
    final buffer = arena<Uint8>(size);
    var count = 0;
    for (var n = _read(fd, buffer, size); n > 0; n = _read(fd, buffer, size)) {
      for (var offset = 0; offset < n;) {
        final event = (buffer + offset).cast<Uint32>();
        if (event[1] & _overflow != 0) throw StateError('Lost directory events');
        if (event[1] == (_open | _directory) && event[3] == 0) count++;
        offset += 16 + event[3];
      }
    }
    return count;
  });
}

List<Object?> _fields(LibraryHit hit) => [
  hit.entry.name,
  hit.entry.path,
  hit.entry.relativeParent,
  hit.entry.modified,
  hit.entry.isFolder,
  hit.kind,
  hit.source,
  hit.start,
  hit.end,
  hit.canvasId,
  hit.revision,
  hit.id,
  hit.position,
  hit.pdf,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('sequential and simultaneous searches preserve ordered library hits', () async {
    final scratch = await Directory.systemTemp.createTemp('search-walk-');
    addTearDown(() => scratch.delete(recursive: true));
    final root = Directory('${scratch.path}/library')..createSync();
    final search = LibrarySearch(root.path, cache: scratch.path);
    addTearDown(search.dispose);
    final cache = search.directory!..createSync(recursive: true);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero);
    core.saveBookmark(name: 'Note');
    final id = List.filled(16, 3);
    final bytes = await core.saveDocument(canvasId: id);
    final names = [for (var i = 0; i < _documents; i++) 'Note $i'];
    File document(String name) => File('${root.path}/$name.cnvl');
    for (final name in names) {
      document(name).writeAsBytesSync(bytes);
    }

    final library = _Listings(root);
    final shards = _Listings(cache);
    final cold = _RevisionStats();
    final index = Stopwatch()..start();
    await IOOverrides.runWithIOOverrides(search.reconcile, cold);
    index.stop();
    final libraryListings = library.take();
    expect(libraryListings, 1);
    final cacheListings = shards.take();
    expect(cacheListings, greaterThan(0));
    expect(cold.calls, 2 * _documents);
    expect(cache.listSync().whereType<File>(), hasLength(_documents));
    if (_benchmark) {
      debugPrintSynchronously(
        'documents=$_documents cold_index_us=${index.elapsedMicroseconds} library_listings=$libraryListings '
        'cache_listings=$cacheListings revision_stats=${cold.calls}',
      );
    }

    int cacheBytes() => cache.listSync().whereType<File>().fold<int>(0, (sum, file) => sum + file.lengthSync());
    if (_benchmark) {
      final remaining = _limit - cacheBytes();
      final padding = File('${cache.path}/padding').openSync(mode: FileMode.write);
      try {
        padding.truncateSync(remaining - 4096);
      } finally {
        padding.closeSync();
      }
      expect(cacheBytes(), _limit - 4096);
    }

    core.renameBookmark(index: 0, newName: 'Edited Note');
    await document(names.first).writeAsBytes(await core.saveDocument(canvasId: id));
    document(names[1]).renameSync(document('Note moved').path);
    names[1] = 'Note moved';
    document(names.removeLast()).deleteSync();
    names.sort();

    Future<List<LibraryHit>> find(LibrarySearch from, String term, Set<SearchKind> kinds) =>
        from.query(term, scope: root.path, include: kinds).expand((batch) => batch).toList();

    final clean = LibrarySearch(root.path, cache: '${scratch.path}/clean');
    addTearDown(clean.dispose);
    const all = {SearchKind.canvas, SearchKind.bookmark};
    final expected = <String, List<LibraryHit>>{};
    for (final term in _terms) {
      final hits = await find(clean, term, all);
      expect(hits.map((h) => h.entry.name), [...names, ...names]);
      expect(hits.take(names.length).map((h) => h.kind), everyElement(SearchKind.canvas));
      expect(hits.skip(names.length).map((h) => h.kind), everyElement(SearchKind.bookmark));
      expect(hits[names.length].source, 'Edited Note');
      expected[term] = hits;
      expect((await find(search, term, all)).map(_fields), hits.map(_fields));
    }
    library.take();
    shards.take();

    for (final kinds in [const {SearchKind.canvas}, all]) {
      final content = kinds.contains(SearchKind.bookmark);
      final reference = [
        for (final term in _terms) expected[term]!.where((h) => kinds.contains(h.kind)).map(_fields).toList(),
      ];
      final samples = {false: <int>[], true: <int>[]};
      final opens = {false: <int>[], true: <int>[]};
      final entryStats = {false: 0, true: 0};
      final stats = {false: _RevisionStats(), true: _RevisionStats()};
      for (var round = 0; round < _rounds; round++) {
        for (final concurrent in [round.isOdd, round.isEven]) {
          Future<(int, List<LibraryHit>)> timed(String term) async {
            final timer = Stopwatch()..start();
            final hits = await find(search, term, kinds);
            return (timer.elapsedMicroseconds, hits);
          }

          final results = await IOOverrides.runWithIOOverrides(
            () async => concurrent
                ? await Future.wait(_terms.map(timed))
                : [for (final term in _terms) await timed(term)],
            stats[concurrent]!,
          );
          final listings = library.take();
          final entries = Set<SearchMatch>.identity();
          for (final (i, (us, hits)) in results.indexed) {
            samples[concurrent]!.add(us);
            expect(hits.map(_fields), reference[i]);
            entries.addAll(hits.take(names.length).map((h) => h.entry));
          }
          final distinct = entries.length ~/ names.length;
          expect(entries.length, distinct * names.length);
          expect(listings, inInclusiveRange(1, distinct));
          if (!concurrent) expect(listings, _terms.length);
          opens[concurrent]!.add(listings);
          entryStats[concurrent] = entryStats[concurrent]! + entries.length;
        }
      }
      expect(shards.take(), 0);
      for (final concurrent in [false, true]) {
        final times = samples[concurrent]!;
        final sorted = times.toList()..sort();
        final p95 = sorted[(sorted.length * .95).ceil() - 1];
        final calls = stats[concurrent]!.calls;
        expect(times, hasLength(_rounds * _terms.length));
        expect(calls, content ? times.length * names.length : 0);
        if (_benchmark) {
          final results = entryStats[concurrent]!;
          final listings = opens[concurrent]!.reduce((a, b) => a + b);
          debugPrintSynchronously(
            'content=$content concurrent=$concurrent directory_opens=$listings open_events=${opens[concurrent]} '
            'walks=${results ~/ names.length} entry_stat_results=$results revision_stats=$calls '
            'p95_us=$p95 samples_us=$times',
          );
        }
      }
    }

    addTearDown(LibrarySearch.endDrawing);
    final cancel = Stopwatch();
    await for (final batch in search.query('note', wanted: () => !LibrarySearch.drawing)) {
      expect(LibrarySearch.drawing, isFalse);
      expect(batch.map(_fields), expected['note']!.take(names.length).map(_fields));
      LibrarySearch.drawing = true;
      cancel.start();
    }
    cancel.stop();
    expect(LibrarySearch.drawing, isTrue);
    LibrarySearch.endDrawing();
    expect((await find(search, 'note', all)).map(_fields), expected['note']!.map(_fields));
    expect(cacheBytes(), lessThanOrEqualTo(_limit));
    if (_benchmark) debugPrintSynchronously('drawing_cancel_us=${cancel.elapsedMicroseconds}');
  }, skip: !Platform.isLinux, timeout: const Timeout(Duration(minutes: 5)));
}
