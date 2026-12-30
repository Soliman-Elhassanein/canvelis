import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/embeds/pdf_finder.dart';
import 'package:canvelis/pdf_links.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/storage_access.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/heavy_scene.dart' show heavyPdfBytes;
import '../support/pdfium.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  late Directory root;
  late LibrarySearch search;
  late File canvas;
  Future<List<LibraryHit>> find(String query) => search.query(query).expand((batch) => batch).toList();
  Future<void> save() async {
    await canvas.writeAsBytes(await core.saveDocument(canvasId: List.filled(16, 3)));
  }

  setUp(() async {
    final scratch = await Directory.systemTemp.createTemp('search-');
    addTearDown(() => scratch.delete(recursive: true));
    root = Directory('${scratch.path}/library')..createSync();
    search = LibrarySearch(root.path, cache: scratch.path);
    canvas = File('${root.path}/Notes.cnvl');
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero);
  });

  test('direct substring scan agrees with cold and warm hits across moved copies', () async {
    const value = '🌊 École درس École';
    expect(core.startText(x: 120, y: 100), isTrue);
    core.addStyledText(text: value, color: 0xff000000, size: 20, wrap: 0, width: 200, height: 40);
    core.saveBookmark(name: 'École');
    await save();
    final copy = await canvas.copy('${root.path}/Copy.cnvl');
    final expected = value.toLowerCase().indexOf('éco');
    for (final name in ['Copy', 'Moved']) {
      if (name == 'Moved') await copy.rename('${root.path}/Moved.cnvl');
      final hits = await find('éco');
      expect(hits.map((h) => h.entry.name).toSet(), {'Notes', name});
      expect(hits.where((h) => h.kind == SearchKind.bookmark), hasLength(2));
      expect(hits.where((h) => h.kind == SearchKind.text).map((h) => h.start), [expected, expected]);
      expect(hits.every((h) => h.source.substring(h.start, h.end) == 'Éco'), isTrue);
    }
    expect(await find('درس'), hasLength(2));
  });

  test('bookmark index survives earlier deletion and rejects renamed or missing targets', () async {
    core.saveBookmark(name: 'Earlier');
    core.saveBookmark(name: 'Target');
    await save();
    final hit = (await find('Target')).single;
    expect(await hit.resolveBookmark(unsaved: false), 1);
    core.deleteBookmark(index: 0);
    expect(await hit.resolveBookmark(unsaved: true), 0);
    core.renameBookmark(index: 0, newName: 'Other');
    expect(await hit.resolveBookmark(unsaved: true), isNull);
    core.deleteBookmark(index: 0);
    expect(await hit.resolveBookmark(unsaved: true), isNull);
    final far = [...hit.position]..[2] = '99999';
    expect(
      hit.bookmarkIndex([(name: 'Target', position: far), (name: 'Target', position: hit.position)], unchanged: false),
      1,
    );
  });

  test('lost watches, equal-length replacement, broken shards and changed roots', () async {
    core.saveBookmark(name: 'Apple');
    await save();
    final stamp = canvas.lastModifiedSync();
    final size = canvas.lengthSync();
    await search.reconcile();
    final cache = search.directory!;
    final shard = cache.listSync().whereType<File>().single;
    shard.writeAsStringSync('broken');
    File('${shard.path}.part').writeAsStringSync('partial');
    expect(await find('Apple'), hasLength(1));
    core.renameBookmark(index: 0, newName: 'Pearl');
    expect(await search.query('Apple', activePath: canvas.path).toList(), isEmpty);
    await save();
    expect(canvas.lengthSync(), size);
    canvas.setLastModifiedSync(stamp);
    final stale = await find('Apple');
    if (stale.isNotEmpty) expect(await stale.single.resolveBookmark(unsaved: false), isNull);
    search = LibrarySearch(root.path, cache: root.parent.path);
    expect(await find('Apple'), isEmpty);
    expect(await find('Pearl'), hasLength(1));
    final other = Directory('${root.parent.path}/elsewhere')..createSync();
    expect(await LibrarySearch(other.path, cache: root.parent.path).query('Pearl').toList(), isEmpty);
    await canvas.delete();
    await search.reconcile();
    expect(cache.listSync(), isEmpty);
  });

  test('canvas search includes unsaved and hidden items and skips deleted text and other canvases', () async {
    pdfiumPath = testPdfium;
    final folder = Directory(CanvasFolder.pdfFolder(root.path))..createSync();
    File('test/fixtures/pdf/reading.pdf').copySync('${folder.path}/Book.pdf');
    const rect = [35.0, 10.0, 540.0, 500.0];
    final pdf = core.addPdf(name: 'Orbit notes', original: false, link: 'Book.pdf', pages: [(1, 3)], rect: rect)!;
    final web = core.addWeb(name: 'Orbit site', address: 'https://a.example/', rect: rect)!;
    core.addVisual(name: 'Orbit model', code: 'trusted', rect: rect);
    final ticket = core.beginAddImages();
    final intake = await core.intakeBytes(
      bytes: File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync(),
      budgetLeft: core.addBudget(ticket: ticket),
    );
    final image = core.addImages(ticket: ticket, items: [intake.item!]).added.single;
    core.renameEmbed(id: image, name: 'Orbit picture');
    core.setFloatingEmbedState(id: web, state: core.FloatingState.minimized);
    core.setFloatingEmbedState(id: pdf, state: core.FloatingState.closed);
    core.saveBookmark(name: 'Orbit start');
    core.startText(x: 120, y: 100);
    final text = core.addStyledText(text: 'Orbit period', color: 0xff000000, size: 20, wrap: 0, width: 200, height: 40)!;
    Future<List<LibraryHit>> local(String q) => search.query(q, canvasOnly: true).expand((batch) => batch).toList();
    final empty = core.addVisual(name: '', code: '', rect: rect);
    final name = core.listEmbeds().singleWhere((e) => e.id == empty).name;
    expect(name, isNotEmpty);
    expect((await local(name)).single.id, empty);
    expect(await local('trusted'), isEmpty);
    expect((await local('orbit')).map((h) => h.kind), unorderedEquals([
      SearchKind.bookmark, SearchKind.text, SearchKind.pdfName, SearchKind.image, SearchKind.web, SearchKind.visual,
    ]));
    expect((await local('number 333')).single.pdf!.page, 2);
    await save();
    core.deleteEmbed(id: text);
    expect(await local('period'), isEmpty);
  });

  test('library PDF pages stay in order across document reopens', () async {
    pdfiumPath = testPdfium;
    final book = File('${root.path}/Book.pdf')..writeAsBytesSync(heavyPdfBytes(35));
    final pages = await libraryPdfPages(book.path).toList();
    expect(pages.map((page) => page.split(' ')[1]), [for (var i = 1; i <= 35; i++) '$i']);
  });

  test('the PDF indexer checks a portable path again when reopening the next batch', () async {
    pdfiumPath = testPdfium;
    final book = File('${root.path}/Book.pdf')..writeAsBytesSync(heavyPdfBytes(35));
    final pages = StreamIterator(libraryPdfPages(book.path, portable: true));
    addTearDown(pages.cancel);
    for (var i = 0; i < 16; i++) {
      expect(await pages.moveNext(), isTrue);
    }
    final moved = book.renameSync('${root.parent.path}/Outside.pdf');
    Link(book.path).createSync(moved.path);
    await expectLater(pages.moveNext(), throwsA(isA<FileSystemException>()));
  }, skip: Platform.isWindows);

  test('library PDF stops and failed reopens release the book', () async {
    pdfiumPath = testPdfium;
    final book = File('${root.path}/Book.pdf')..writeAsBytesSync(heavyPdfBytes(35));
    bool open() => Directory('/proc/self/fd').listSync(followLinks: false).whereType<Link>()
        .any((link) => link.existsSync() && link.targetSync().startsWith(root.path));
    await for (final _ in libraryPdfPages(book.path).skip(16)) {
      expect(open(), isTrue);
      break;
    }
    expect(open(), isFalse);
    var read = 0;
    Future<void> replaceDuringRead() async {
      await for (final _ in libraryPdfPages(book.path)) {
        if (++read == 1) {
          book.renameSync('${root.path}/Old.pdf');
          File('test/fixtures/pdf/reading.pdf').copySync(book.path);
        }
      }
    }
    await expectLater(replaceDuringRead(), throwsA(isA<FileSystemException>()));
    expect(read, 16);
    expect(open(), isFalse);
  }, skip: !Platform.isLinux);

  test('shared PDF pages reuse text and locate live geometry after a page change', () async {
    pdfiumPath = testPdfium;
    final folder = Directory(CanvasFolder.pdfFolder(root.path))..createSync();
    final pdf = File('test/fixtures/pdf/reading.pdf').copySync('${folder.path}/Book.pdf');
    final id = core.addPdf(
      name: 'Physics',
      original: false,
      link: 'Book.pdf',
      pages: [(1, 3)],
      rect: [35, 10, 540, 500],
    );
    expect(id, isNotNull);
    await save();
    await canvas.copy('${root.path}/Shared.cnvl');
    final hits = await find('number 333');
    expect(hits, hasLength(2));
    expect(hits.first.id, id);
    expect(hits.first.pdf!.page, 2);
    expect(search.directory!.listSync().where((e) => e.path.contains('/pdf-')), hasLength(1));
    final cache = search.directory!;
    for (final file in cache.listSync()) {
      await file.delete();
    }
    final rows = await find('th');
    expect(rows, isNotEmpty);
    expect(cache.listSync(), isEmpty);
    expect(rows.map((hit) => (hit.entry.path, hit.pdf!.page)).toSet(), hasLength(rows.length));
    expect(await find('x'), isEmpty);
    await openPdf(pdf.path);
    addTearDown(() => closePdf(pdf.path));
    final finder = PdfFinder(
      path: pdf.path,
      pages: [1, 2, 3],
      startPage: () => 1,
      show: (hit) {
        expect(hit.lines, isNotEmpty);
        expect(hit.page, 2);
      },
    );
    addTearDown(finder.dispose);
    await finder.locate('number 333', 2);
    expect(finder.current, 0);
    File('test/fixtures/pdf/poppler.pdf').copySync(pdf.path);
    expect(await hits.first.currentPdf(), isFalse);
    expect(await find('number 333'), isEmpty);
  });

  test('warm text boxes keep only the first substring and drop deleted text', () async {
    const line = 'A long word reappears in the middle of this sentence. Reappear reappears and disappears.';
    core.startText(x: 120, y: 100);
    final id = core.addStyledText(text: line, color: 0xff000000, size: 20, wrap: 0, width: 200, height: 40)!;
    await save();
    await search.reconcile();
    final matches = await find('appear');
    expect(matches.single.start, line.toLowerCase().indexOf('appear'));
    expect(await find('e'), hasLength(1));
    expect((await find('e')).single.kind, SearchKind.canvas);
    expect(await find('this sentence'), hasLength(1));
    expect(core.deleteEmbed(id: id), isTrue);
    expect(await search.query('appear', activePath: canvas.path).toList(), isEmpty);
    await save();
    expect(await find('appear'), isEmpty);
  });

  test('a full cache still searches uncached canvases and honours cancellation', () async {
    core.saveBookmark(name: 'Overflow');
    await save();
    final cache = search.directory!..createSync(recursive: true);
    final full = File('${cache.path}/full').openSync(mode: FileMode.write);
    full.truncateSync(256 * 1024 * 1024);
    full.closeSync();
    expect(await find('flow'), hasLength(1));
    expect(cache.listSync(), hasLength(1));
    expect(await search.query('flow', wanted: () => false).toList(), isEmpty);
  });

  test('search resolves a saved original from its canvas after moving the library', () async {
    pdfiumPath = testPdfium;
    final notes = Directory('${root.path}/Term')..createSync();
    canvas = File('${notes.path}/Notes.cnvl');
    final books = Directory('${root.path}/Books')..createSync();
    File('test/fixtures/pdf/reading.pdf').copySync('${books.path}/كتاب X.pdf');
    core.addPdf(name: 'Physics', original: true, link: '../Books/كتاب X.pdf',
        pages: [(2, 1)], rect: [35, 10, 540, 500]);
    await save();
    final moved = root.renameSync('${root.parent.path}/Moved');
    search = LibrarySearch(moved.path, cache: moved.parent.path);
    final hit = (await find('number 333')).single;
    expect(File(hit.pdf!.path).uri, File('${moved.path}/Books/كتاب X.pdf').uri);
    expect(await hit.currentPdf(), isTrue);
    if (!Platform.isWindows) {
      final original = File(hit.pdf!.path).renameSync('${moved.parent.path}/Private.pdf');
      Link(hit.pdf!.path).createSync(original.path);
      expect(await hit.currentPdf(), isFalse);
      expect(await find('number 333'), isEmpty);
    }
  });

  test('without a library only the picking canvas can search its selected PDF', () async {
    pdfiumPath = testPdfium;
    final book = File('test/fixtures/pdf/reading.pdf').copySync('${root.path}/Book.pdf');
    final links = PdfLinks(null, canvas.path);
    final link = links.picked(book.path);
    core.addPdf(name: 'Book', original: true, link: link, pages: [(2, 1)], rect: [35, 10, 540, 500]);
    final direct = LibrarySearch('', cache: root.parent.path, activeLinks: links);
    Future<List<LibraryHit>> scan(String active) =>
        direct.query('number 333', canvasOnly: true, activePath: active).expand((batch) => batch).toList();
    expect((await scan(canvas.path)).single.pdf!.path, book.path);
    expect(await scan('${root.path}/Other.cnvl'), isEmpty);
    expect(direct.directory, isNull);
    final reopened = LibrarySearch('', cache: root.parent.path, activeLinks: PdfLinks(null, canvas.path));
    expect(await reopened.query('number 333', canvasOnly: true, activePath: canvas.path).toList(), isEmpty);
  });

  test('search shares a picked original only with the active canvas', () async {
    pdfiumPath = testPdfium;
    final book = File('test/fixtures/pdf/reading.pdf').copySync('${root.parent.path}/Outside.pdf');
    final links = PdfLinks(root.path, canvas.path);
    core.addPdf(name: 'Physics', original: true, link: links.picked(book.path),
        pages: [(2, 1)], rect: [35, 10, 540, 500]);
    await save();
    await canvas.copy('${root.path}/Other.cnvl');
    expect(await find('number 333'), isEmpty);
    search = LibrarySearch(root.path, cache: root.parent.path, activeLinks: links);
    final hits = await search.query('number 333', activePath: canvas.path).expand((batch) => batch).toList();
    expect(File(hits.single.entry.path).uri, canvas.uri);
  });

  test('a paused search cannot index or expose a PDF redirected before resuming', () async {
    pdfiumPath = testPdfium;
    final book = File('test/fixtures/pdf/outline.pdf').copySync('${root.path}/Inside.pdf');
    final outside = File('test/fixtures/pdf/reading.pdf').copySync('${root.parent.path}/Outside.pdf');
    core.addPdf(name: 'number 333', original: true, link: 'Inside.pdf', pages: [(2, 1)], rect: [35, 10, 540, 500]);
    await save();
    LibrarySearch.drawing = true;
    addTearDown(LibrarySearch.endDrawing);
    final batches = StreamIterator(search.query('number 333', activePath: canvas.path, canvasOnly: true));
    addTearDown(batches.cancel);
    expect(await batches.moveNext(), isTrue);
    expect(batches.current.single.kind, SearchKind.pdfName);
    final pending = batches.moveNext();
    await Future<void>.delayed(Duration.zero);
    book.renameSync('${root.path}/Retired.pdf');
    Link(book.path).createSync(outside.path);
    LibrarySearch.endDrawing();
    expect(await pending, isFalse);
    expect(search.directory!.existsSync() ? search.directory!.listSync() : [], isEmpty);
  }, skip: Platform.isWindows);

  test('search cannot follow relative originals through symlinks outside the library', () async {
    pdfiumPath = testPdfium;
    final outside = File('test/fixtures/pdf/reading.pdf').copySync('${root.parent.path}/Private.pdf');
    Link('${root.path}/Alias.pdf').createSync(outside.path);
    core.addPdf(name: 'Physics', original: true, link: 'Alias.pdf',
        pages: [(2, 1)], rect: [35, 10, 540, 500]);
    await save();
    expect(await find('number 333'), isEmpty);
  }, skip: Platform.isWindows);

  test('a paused search waits for a current provider grant before opening a document', () async {
    pdfiumPath = testPdfium;
    const uri = 'content://provider/document/Book.pdf';
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var allowed = true;
    final requests = <bool>[];
    messenger.setMockMethodCallHandler(storageAccessChannel, (call) async {
      if (call.method != 'openPdf') return null;
      requests.add(allowed);
      return allowed ? File('test/fixtures/pdf/reading.pdf').absolute.path : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(storageAccessChannel, null));
    core.addPdf(name: 'number 333', original: true, link: uri, pages: [(2, 1)], rect: [35, 10, 540, 500]);
    LibrarySearch.drawing = true;
    addTearDown(LibrarySearch.endDrawing);
    final batches = StreamIterator(search.query('number 333', activePath: canvas.path, canvasOnly: true));
    addTearDown(batches.cancel);
    expect(await batches.moveNext(), isTrue);
    expect(batches.current.single.kind, SearchKind.pdfName);
    final pending = batches.moveNext();
    await Future<void>.delayed(Duration.zero);
    allowed = false;
    LibrarySearch.endDrawing();
    expect(await pending, isFalse);
    expect(requests, [false]);
  });

  for (final pause in [true, false]) {
    test('revocation while opening a provider prevents indexing and the first result batch (pause $pause)', () async {
      pdfiumPath = testPdfium;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final opened = Completer<void>();
      var granted = true;
      var descriptors = 0;
      messenger.setMockMethodCallHandler(storageAccessChannel, (call) async {
        if (call.method == 'openPdf') {
          if (!granted) return null;
          descriptors++;
          if (!opened.isCompleted) {
            if (pause) LibrarySearch.drawing = true;
            granted = false;
            opened.complete();
          }
          return File('test/fixtures/pdf/reading.pdf').absolute.path;
        }
        descriptors--;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(storageAccessChannel, null));
      addTearDown(LibrarySearch.endDrawing);
      core.addPdf(name: 'Book', original: true, link: 'content://provider/document/Book.pdf',
          pages: [(2, 1)], rect: [35, 10, 540, 500]);
      Future<List<LibraryHit>> scan() => search.query('number 333', canvasOnly: true, activePath: canvas.path)
          .expand((batch) => batch).toList();
      final pending = scan();
      await opened.future;
      await Future<void>.delayed(Duration.zero);
      LibrarySearch.endDrawing();
      expect(await pending, isEmpty);
      expect(descriptors, 0);
      expect(search.directory!.existsSync() ? search.directory!.listSync() : [], isEmpty);
      granted = true;
      expect(await scan(), hasLength(1));
      expect(descriptors, 0);
    });
  }

  test('revoking a provider after the first PDF batch hides the remaining cached pages', () async {
    pdfiumPath = testPdfium;
    final book = File('${root.path}/Book.pdf')..writeAsBytesSync(heavyPdfBytes(33));
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var granted = true;
    var descriptors = 0;
    messenger.setMockMethodCallHandler(storageAccessChannel, (call) async {
      if (call.method == 'openPdf') {
        if (!granted) return null;
        descriptors++;
        return book.path;
      }
      descriptors--;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(storageAccessChannel, null));
    core.addPdf(name: 'Title', original: true, link: 'content://provider/document/Book.pdf',
        pages: [(0, 33)], rect: [35, 10, 540, 500]);
    Stream<List<LibraryHit>> scan() => search.query('Page', canvasOnly: true, activePath: canvas.path, include: {SearchKind.pdf});
    expect(await scan().expand((batch) => batch).length, 33);
    final batches = StreamIterator(scan());
    addTearDown(batches.cancel);
    expect(await batches.moveNext(), isTrue);
    expect(batches.current, hasLength(32));
    granted = false;
    expect(await batches.moveNext(), isFalse);
    expect(descriptors, 0);
  });

  test('concurrent searches release linked PDF descriptors and replace shards together', () async {
    pdfiumPath = testPdfium;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var open = 0;
    messenger.setMockMethodCallHandler(storageAccessChannel, (call) async {
      if (call.method == 'openPdf') {
        open++;
        return File('test/fixtures/pdf/reading.pdf').absolute.path;
      }
      open--;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(storageAccessChannel, null));
    expect(
      core.addPdf(
        name: 'Physics',
        original: true,
        link: 'content://documents/book.pdf',
        pages: [(2, 1)],
        rect: [35, 10, 540, 500],
      ),
      isNotNull,
    );
    await save();
    final results = await Future.wait([find('number 333'), find('333')]);
    expect(results.every((items) => items.isNotEmpty), isTrue);
    expect(await results.first.single.currentPdf(), isTrue);
    expect(open, 0);
    expect(search.directory!.listSync(), hasLength(2));
  });

  test('one-character names work without starting text or PDF indexing', () async {
    core.saveBookmark(name: 'North');
    await save();
    expect((await find('n')).map((hit) => hit.kind), [SearchKind.canvas, SearchKind.bookmark]);
  });

  testWidgets('short pauses between strokes keep parsing suspended', (tester) async {
    LibrarySearch.drawing = true;
    LibrarySearch.drawing = false;
    await tester.pump(const Duration(milliseconds: 1900));
    expect(LibrarySearch.drawing, isTrue);
    LibrarySearch.drawing = true;
    await tester.pump(const Duration(milliseconds: 200));
    expect(LibrarySearch.drawing, isTrue);
    LibrarySearch.drawing = false;
    await tester.pump(const Duration(seconds: 2));
    expect(LibrarySearch.drawing, isFalse);
  });

  testWidgets('superseded typing is cancelled before reading the library', (tester) async {
    var current = true;
    var complete = false;
    search
        .query(
          'new',
          wanted: () {
            return current;
          },
        )
        .listen((_) => fail('Obsolete results'), onDone: () => complete = true);
    await tester.pump();
    await tester.pump(PdfFinder.typingPause - const Duration(milliseconds: 1));
    expect(complete, isFalse);
    current = false;
    await tester.pump(const Duration(milliseconds: 1));
    expect(complete, isTrue);
  });
}
