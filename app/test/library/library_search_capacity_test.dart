import 'dart:io';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const _benchmark = bool.fromEnvironment('LIBRARY_SEARCH_BENCH');
const _count = _benchmark ? 512 : 6;
const _limit = 256 * 1024 * 1024;

Future<List<LibraryHit>> _find(LibrarySearch search) =>
    search.query('orbit').expand((batch) => batch).toList();

List<Object?> _fields(LibraryHit hit) => [
  hit.entry.path,
  hit.entry.name,
  hit.entry.relativeParent,
  hit.kind,
  hit.source,
  hit.start,
  hit.end,
  hit.canvasId,
  hit.revision,
  hit.id,
  hit.position,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('library searches match clean rebuilds across external changes', () async {
    final scratch = await Directory.systemTemp.createTemp('search-capacity-');
    addTearDown(() => scratch.delete(recursive: true));
    final root = Directory('${scratch.path}/library')..createSync();
    final search = LibrarySearch(root.path, cache: scratch.path);
    addTearDown(search.dispose);
    final cache = search.directory!;
    int bytes() => cache.listSync().whereType<File>().fold<int>(0, (sum, file) => sum + file.lengthSync());

    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero);
    core.saveBookmark(name: 'Orbit');
    final id = List.filled(16, 3);
    final original = await core.saveDocument(canvasId: id);
    final names = [for (var i = 0; i < _count; i++) 'Note$i'];
    File file(String name) => File('${root.path}/$name.cnvl');
    for (final name in names) {
      await file(name).writeAsBytes(original);
    }

    final cold = Stopwatch()..start();
    await search.reconcile();
    cold.stop();
    expect(cache.listSync(), hasLength(_count));
    if (_benchmark) {
      debugPrint('documents=$_count cold_index_us=${cold.elapsedMicroseconds} bytes=${bytes()}');
    }

    Future<void> compare(String phase) async {
      final timer = Stopwatch()..start();
      final first = await _find(search);
      timer.stop();
      final expected = first.map(_fields).toList();
      final samples = <int>[];
      for (var i = 0; i < (_benchmark ? 40 : 2); i++) {
        final watch = Stopwatch()..start();
        final hits = await _find(search);
        watch.stop();
        samples.add(watch.elapsedMicroseconds);
        expect(hits.map(_fields), expected, reason: phase);
      }
      if (_benchmark) {
        final sorted = samples.toList()..sort();
        final p95 = sorted[(sorted.length * .95).ceil() - 1];
        debugPrint('$phase first_us=${timer.elapsedMicroseconds} p95_us=$p95 samples_us=$samples');
      }
      final clean = LibrarySearch(root.path, cache: '${scratch.path}/$phase');
      try {
        expect((await _find(clean)).map(_fields), expected, reason: phase);
      } finally {
        clean.dispose();
      }
      expect(first.map((hit) => hit.entry.name), names.toList()..sort());
      expect(first.map((hit) => hit.kind), everyElement(SearchKind.bookmark));
      final edited = first.singleWhere((hit) => hit.entry.name == 'Note0');
      expect(edited.source, phase == 'warm' ? 'Orbit' : 'Orbit edited');
      expect(bytes(), lessThanOrEqualTo(_limit));
    }

    await compare('warm');
    if (_benchmark) {
      final padding = File('${cache.path}/padding').openSync(mode: FileMode.write);
      try {
        padding.truncateSync(_limit - bytes() - 4096);
      } finally {
        padding.closeSync();
      }
      expect(bytes(), _limit - 4096);
    }
    core.renameBookmark(index: 0, newName: 'Orbit edited');
    await file('Note0').writeAsBytes(await core.saveDocument(canvasId: id));
    await compare('edited');
    await file(names[1]).rename(file('Moved').path);
    names[1] = 'Moved';
    await compare('renamed');
    await file(names.removeLast()).delete();
    await compare('deleted');

    addTearDown(LibrarySearch.endDrawing);
    final cancel = Stopwatch();
    await for (final batch in search.query('orbit', wanted: () => !LibrarySearch.drawing)) {
      expect(LibrarySearch.drawing, isFalse);
      expect(batch, isNotEmpty);
      LibrarySearch.drawing = true;
      cancel.start();
    }
    cancel.stop();
    expect(LibrarySearch.drawing, isTrue);
    if (_benchmark) debugPrint('drawing_cancel_us=${cancel.elapsedMicroseconds}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
