import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/pdf_worker.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/main.dart' show CanvasScreen, openCanvasAtPath;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_short_write.dart';
import '../../support/pdf_windows.dart';
import '../../support/pump.dart';

void main() {
  setUpPdfWindows();

  Future<Rect> openToDraw(WidgetTester tester) async {
    await open(tester, pdfTool: PdfTool.canvas);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    return tester.getRect(find.byType(PdfPagesView));
  }

  Future<void> draw(WidgetTester tester, Rect page, {double down = 0}) async {
    await tester.dragFrom(page.center + Offset(0, down), const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester, 80);
  }

  void pick(WidgetTester tester, String path) {
    const channel = MethodChannel('plugins.flutter.io/file_selector');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => [path]);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  testWidgets('a damaged PDF says so, and a missing one is found again with its Canvelis marks', (tester) async {
    File('${folder.path}/PDFs/bad.pdf').writeAsStringSync('not a PDF');
    final bad = add(link: 'bad.pdf');
    await open(tester, pdfTool: PdfTool.canvas);
    expect(find.textContaining('It may be damaged.'), findsOneWidget);
    await close(tester);
    core.deleteEmbed(id: bad);

    final id = add(link: 'gone.pdf', pages: [(2, 7)]);
    core.changePdfMarks(id: id, remove: const [], add: [
      core.PdfMarkData(page: 2, color: 0xFF000000, kind: core.PdfMarkKind.note, places: Float32List.fromList([0.5, 0.5]), width: 0, text: 'Kept'),
    ]);
    final steps = core.canUndo();
    await open(tester, pdfTool: PdfTool.canvas);
    expect(find.text('Canvelis can’t find “gone.pdf”. It may have been moved or renamed.'), findsOneWidget);
    pick(tester, 'test/fixtures/pdf/signed.pdf');
    await tester.tap(find.text('Find file'));
    await wait(tester);
    expect(find.textContaining("doesn't have all the pages"), findsOneWidget);
    expect(core.pdfEmbed(id: id)!.link, 'gone.pdf');
    pick(tester, file().path);
    await tester.tap(find.text('Find file'));
    await wait(tester, 40);
    expect(find.byType(PdfPagesView), findsOneWidget);
    expect(core.pdfEmbed(id: id)!.link, 'reading.pdf');
    expect(core.pdfMarks(id: id).single.text, 'Kept');
    expect(core.canUndo(), steps);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('without a library a missing copy keeps its name and cannot become an original', (tester) async {
    final id = add(link: 'Book X.pdf');
    final picked = file().copySync('${folder.path}/Book X.pdf');
    final before = picked.readAsBytesSync();
    await open(tester, canvasPath: '${folder.path}/Notes.cnvl', settings: const DeviceSettings());
    final message = find.text('Canvelis can’t find “Book X.pdf”. It may have been moved or renamed.');
    expect(message, findsOneWidget);
    pick(tester, picked.path);
    await tester.tap(find.text('Find file'));
    await wait(tester, 40);
    expect(message, findsOneWidget);
    expect(find.text('Choose a canvas folder first.'), findsOneWidget);
    expect(find.textContaining('damaged'), findsNothing);
    expect(find.byType(PdfPagesView), findsNothing);
    final embed = core.pdfEmbed(id: id)!;
    expect((embed.original, embed.link), (false, 'Book X.pdf'));
    expect(picked.readAsBytesSync(), before);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a copy imported after switching libraries reads the new library bytes', (tester) async {
    final next = Directory('${folder.path}/Next')..createSync();
    final source = file();
    final copy = await tester.runAsync(() => core.copyPdf(source: source.path, folder: '${next.path}/PDFs'));
    final name = copy!.fileName!;
    final stale = file('outline').copySync('${folder.path}/PDFs/$name');
    final canvas = '${folder.path}/Notes.cnvl';
    await open(tester, canvasPath: canvas);
    await open(tester, canvasPath: canvas, settings: DeviceSettings(canvasFolder: next.path, defaultPdfTool: PdfTool.canvas));
    pick(tester, source.path);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await pumpUntilFound(tester, find.text('Add PDF'));
    await tester.tap(find.text('Add PDF'));
    final addButton = find.byKey(const ValueKey('pdf-add'));
    await pumpUntilFound(tester, addButton);
    await tester.tap(addButton);
    await pumpUntilFound(tester, find.byType(PdfPagesView));
    await wait(tester);
    final pdf = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pdf;
    expect(pdf.path, '${next.path}/PDFs/$name');
    final before = source.readAsBytesSync();
    expect(File(pdf.path).readAsBytesSync(), before);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await draw(tester, tester.getRect(find.byType(PdfPagesView)));
    expect(File(pdf.path).lengthSync(), greaterThan(before.length));
    expect(source.readAsBytesSync(), before);
    expect(stale.readAsBytesSync(), file('outline').readAsBytesSync());
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a late failed save stays pending without reopening the retired original', (tester) async {
    final next = Directory('${folder.path}/Other')..createSync();
    final canvas = '${folder.path}/Notes.cnvl';
    core.addPdf(name: 'Book', original: true, link: 'PDFs/reading.pdf', pages: [(2, 7)], rect: [300, 150, 540, 500]);
    await open(tester, canvasPath: canvas);
    final windows = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final pdf = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pdf;
    pdf.change(const [AddPdfMark(2, PdfNoteMark(id: 'canvelis-pending', color: 0xffc98a42, at: (x: .5, y: .5), text: 'Keep'))]);
    await wait(tester, 5);
    final moved = file().renameSync('${folder.path}/Private.pdf');
    final before = moved.readAsBytesSync();
    final alias = Link(file().path)..createSync(moved.path);
    var saved = false;
    final saving = pdf.save().then((_) => saved = true);
    final draining = windows.save().then((_) => saved);
    final pending = windows.unsaved;
    windows.links.update(next.path, canvas, sameCanvas: true);
    windows.libraryChanged(sameCanvas: true);
    await open(tester, canvasPath: canvas, settings: DeviceSettings(canvasFolder: next.path));
    expect(await draining, isTrue);
    await saving;
    await wait(tester, 80);
    expect(moved.readAsBytesSync(), before);
    expect(pending, isTrue);
    expect(windows.unsaved, isTrue);
    expect(find.byType(PdfPagesView), findsNothing);
    alias.deleteSync();
    moved.renameSync(file().path);
    await open(tester, canvasPath: canvas);
    await wait(tester, 80);
    expect((await marksIn(tester, 2)).single.id, 'canvelis-pending');
    expect(windows.unsaved, isFalse);
    await close(tester);
  }, skip: !Platform.isLinux);

  Uint8List replaceReading(String letter) {
    final before = file().statSync();
    final bytes = file().readAsBytesSync();
    final offset = String.fromCharCodes(bytes).indexOf('eading book');
    expect(offset, greaterThan(0));
    bytes[offset - 1] = letter.codeUnitAt(0);
    final replacement = File('${folder.path}/replacement.pdf')..writeAsBytesSync(bytes);
    expect(Process.runSync('touch', ['-r', file().path, replacement.path]).exitCode, 0);
    replacement.renameSync(file().path);
    expect(file().lengthSync(), before.size);
    expect(file().statSync().modified, before.modified);
    return bytes;
  }

  for (final mode in ['different size', 'same metadata', 'swap again']) {
    testWidgets('a pending mark needs confirmation before applying to a replacement after returning ($mode)', (tester) async {
      final next = Directory('${folder.path}/Other')..createSync();
      final canvas = '${folder.path}/Notes.cnvl';
      core.addPdf(name: 'Book', original: true, link: 'PDFs/reading.pdf', pages: [(2, 1)], rect: [300, 150, 540, 500]);
      file().setLastModifiedSync(DateTime.utc(2025));
      await open(tester, canvasPath: canvas);
      final windows = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      final pdf = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pdf;
      pdf.change(const [AddPdfMark(2, PdfNoteMark(id: 'canvelis-pending', color: 0xffc98a42, at: (x: .5, y: .5), text: 'Keep'))]);
      await wait(tester, 5);
      final Uint8List replacement;
      if (mode == 'different size') {
        final original = file().renameSync('${folder.path}/Original.pdf');
        replacement = file('outline').copySync(file().path).readAsBytesSync();
        expect(replacement.length, isNot(original.lengthSync()));
      } else {
        replacement = replaceReading('B');
      }
      final saving = pdf.save();
      windows.links.update(next.path, canvas, sameCanvas: true);
      windows.libraryChanged(sameCanvas: true);
      await open(tester, canvasPath: canvas, settings: DeviceSettings(canvasFolder: next.path));
      await saving;
      expect(windows.unsaved, isTrue);
      await open(tester, canvasPath: canvas);
      await wait(tester, 80);
      expect(file().readAsBytesSync(), replacement);
      expect(find.text('This PDF has changed'), findsOneWidget);
      if (mode == 'swap again') {
        final third = replaceReading('C');
        await tester.tap(find.text('Add my marks'));
        await wait(tester, 80);
        expect(file().readAsBytesSync(), third);
        expect(windows.unsaved, isTrue);
        expect(find.text('This PDF has changed'), findsOneWidget);
        await tester.tap(find.text('Add my marks'));
        await wait(tester, 80);
        expect(file().readAsBytesSync().sublist(0, third.length), third);
        expect((await marksIn(tester, 2)).single.id, 'canvelis-pending');
      } else {
        await tester.tap(find.text('Drop my marks'));
        await wait(tester, 80);
        expect(file().readAsBytesSync(), replacement);
      }
      expect(windows.unsaved, isFalse);
      await close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('Undo asks before editing a replacement with the same mark ID, size and timestamp', (tester) async {
    final canvas = '${folder.path}/PDFs/Notes.cnvl';
    core.addPdf(name: 'Book', original: true, link: 'reading.pdf', pages: [(2, 1)], rect: [300, 150, 540, 500]);
    await open(tester, canvasPath: canvas,
        settings: DeviceSettings(canvasFolder: file().parent.path, defaultPdfTool: PdfTool.canvas));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await draw(tester, tester.getRect(find.byType(PdfPagesView)));
    final id = (await marksIn(tester, 2)).single.id;
    final replacement = replaceReading('B');
    await open(tester, canvasPath: canvas, pdfTool: PdfTool.canvas);
    await undo(tester);
    await wait(tester, 80);
    expect(file().readAsBytesSync(), replacement);
    expect((await marksIn(tester, 2)).single.id, id);
    expect(find.text('This PDF has changed'), findsOneWidget);
    await tester.tap(find.text('Add my marks'));
    await wait(tester, 80);
    expect(await marksIn(tester, 2), isEmpty);
    await close(tester);
  }, skip: !Platform.isLinux);

  for (final mode in ['parent', 'return', 'unavailable', 'locked']) {
    testWidgets('Undo and Redo follow the original across a library change ($mode)', (tester) async {
      final locked = mode == 'locked';
      if (locked) File('test/fixtures/pdf/locked_aes.pdf').copySync(file().path);
      final page = locked ? 1 : 2;
      final canvas = '${folder.path}/PDFs/Notes.cnvl';
      final settings = DeviceSettings(canvasFolder: file().parent.path, defaultPdfTool: PdfTool.canvas);
      core.addPdf(name: 'Book', original: true, link: 'reading.pdf', pages: [(page, locked ? 1 : 7)], rect: [300, 150, 540, 500]);
      Future<void> unlock() async {
        await tester.enterText(find.byKey(const ValueKey('pdf-password')), 'open');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await wait(tester);
      }
      Future<List<PdfMark>> marks() => marksIn(tester, page, password: locked ? 'open' : null);
      await open(tester, canvasPath: canvas, settings: settings);
      if (locked) await unlock();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await draw(tester, tester.getRect(find.byType(PdfPagesView)));
      expect(await marks(), hasLength(1));
      if (mode == 'return' || mode == 'unavailable') {
        final other = Directory('${folder.path}/Other')..createSync();
        await open(tester, canvasPath: canvas, settings: DeviceSettings(canvasFolder: other.path));
        expect(find.byType(PdfPagesView), findsNothing);
        if (mode == 'unavailable') {
          await undo(tester);
          await wait(tester, 80);
          expect(await marks(), hasLength(1));
          expect(tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.unsaved, isFalse);
        }
        await open(tester, canvasPath: canvas, settings: settings);
      } else {
        await open(tester, canvasPath: canvas, pdfTool: PdfTool.canvas);
      }
      if (mode != 'unavailable') await undo(tester);
      await wait(tester, 80);
      if (locked) {
        expect(core.canRedo(), isTrue);
        expect(await marks(), hasLength(1));
        await unlock();
        await wait(tester, 80);
      }
      expect(await marks(), isEmpty);
      expect(core.canRedo(), isTrue);
      await undo(tester, redo: true);
      await wait(tester, 80);
      expect(await marks(), hasLength(1));
      await close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('a library change retires the previous copy and its original grants', (tester) async {
    final other = Directory('${folder.path}/Other')..createSync();
    final copies = Directory('${other.path}/PDFs')..createSync();
    final next = file('outline').copySync('${copies.path}/reading.pdf');
    final canvas = '${folder.path}/Notes.cnvl';
    add(link: 'reading.pdf', pages: [(0, 1)]);
    await open(tester, canvasPath: canvas);
    final first = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pdf;
    expect(first.path, file().path);
    await open(tester, canvasPath: canvas, settings: DeviceSettings(canvasFolder: other.path));
    final current = tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pdf;
    expect(first.closed, isTrue);
    expect(current.path, next.path);
    final links = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.links;
    expect(links.resolve('PDFs/reading.pdf'), isNull);
    await close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('renaming the active canvas preserves its exact picked original for PDF search', (tester) async {
    final root = Directory('${folder.path}/Notes')..createSync();
    final settings = DeviceSettings(canvasFolder: root.path);
    core.addPdf(name: 'Title', original: true, link: '../PDFs/reading.pdf', pages: [(2, 1)], rect: [300, 150, 540, 500]);
    await open(tester, canvasPath: '${root.path}/Before.cnvl', settings: settings);
    pick(tester, file().path);
    await tester.tap(find.text('Find file'));
    await wait(tester, 40);
    final renamed = '${root.path}/After.cnvl';
    await open(tester, canvasPath: renamed, settings: settings);
    final links = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.links;
    final search = LibrarySearch(root.path, cache: folder.path, activeLinks: links);
    final hits = await tester.runAsync(() => search.query('number 333', canvasOnly: true, activePath: renamed,
        include: {SearchKind.pdf}).expand((batch) => batch).toList());
    expect(hits!.single.pdf!.path, file().path);
    await open(tester, canvasPath: renamed, settings: DeviceSettings(canvasFolder: '${folder.path}/Other'));
    expect(find.text('Find file'), findsOneWidget);
    expect(links.resolve('../PDFs/reading.pdf'), isNull);
    final stale = await tester.runAsync(() => search.query('number 333', canvasOnly: true, activePath: renamed,
        include: {SearchKind.pdf}).expand((batch) => batch).toList());
    expect(stale, isEmpty);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a long missing name wraps and Find file remains reachable', (tester) async {
    final name = '${'Chapter' * 28}.pdf';
    core.addPdf(name: 'Title', original: true, link: 'Books/$name', pages: [(2, 1)], rect: [300, 150, 320, 300]);
    await open(tester, canvasPath: '${folder.path}/Notes.cnvl');
    final message = find.text('Canvelis can’t find “$name”. It may have been moved or renamed.');
    expect(tester.getSize(message).height, greaterThan(80));
    final button = find.text('Find file');
    await tester.ensureVisible(button);
    await tester.pump();
    expect(button.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('an unselected sibling cannot open until Find file grants that exact original', (tester) async {
    final root = Directory('${folder.path}/Canvelis')..createSync();
    final books = Directory('${folder.path}/Books')..createSync();
    final picked = file().copySync('${books.path}/Book X.pdf');
    final id = core.addPdf(name: 'Title', original: true, link: '../Books/Book X.pdf',
        pages: [(2, 1)], rect: [300, 150, 540, 500])!;
    await open(tester, canvasPath: '${root.path}/Notes.cnvl', settings: DeviceSettings(canvasFolder: root.path));
    expect(find.text('Canvelis can’t find “Book X.pdf”. It may have been moved or renamed.'), findsOneWidget);
    pick(tester, picked.path);
    await tester.tap(find.text('Find file'));
    await wait(tester, 40);
    expect(tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pdf.path, picked.path);
    expect(core.pdfEmbed(id: id)!.link, '../Books/Book X.pdf');
    await close(tester);
    await open(tester, canvasPath: '${root.path}/Notes.cnvl', settings: DeviceSettings(canvasFolder: root.path));
    expect(find.text('Find file'), findsOneWidget);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a denied provider link shows its filename without opening a local namesake', (tester) async {
    const channel = MethodChannel('canvelis/storage');
    const uri = 'content://provider/document/primary%3ABooks%2FBook%20X.pdf';
    final messenger = tester.binding.defaultBinaryMessenger;
    final requests = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'openPdf') requests.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    file().copySync('${folder.path}/Book X.pdf');
    core.addPdf(name: 'Other title', original: true, link: uri, pages: [(2, 1)], rect: [300, 150, 540, 500]);
    await open(tester, canvasPath: '${folder.path}/Notes.cnvl');
    expect(requests, isNotEmpty);
    expect(requests, everyElement(uri));
    expect(find.text('Canvelis can’t find “Book X.pdf”. It may have been moved or renamed.'), findsOneWidget);
    expect(find.text('Find file'), findsOneWidget);
    expect(find.byType(PdfPagesView), findsNothing);
    await close(tester);
  });

  testWidgets('Find file stores the selected original relative to a nested canvas', (tester) async {
    final notes = Directory('${folder.path}/Canvelis/Term')..createSync(recursive: true);
    final books = Directory('${folder.path}/Books')..createSync();
    final picked = file().copySync('${books.path}/كتاب X.pdf');
    final id = core.addPdf(name: 'Custom title', original: true, link: '${folder.path}/old/Book X.pdf',
        pages: [(2, 7)], rect: [300, 150, 540, 500])!;
    core.setPdfView(id: id, page: 3, down: .25, across: .25, zoom: 2);
    await open(tester, canvasPath: '${notes.path}/Notes.cnvl',
        settings: DeviceSettings(canvasFolder: notes.parent.path));
    expect(find.text('Canvelis can’t find “Book X.pdf”. It may have been moved or renamed.'), findsOneWidget);
    pick(tester, picked.path);
    await tester.tap(find.text('Find file'));
    await wait(tester, 40);
    expect(find.byType(PdfPagesView), findsOneWidget);
    final embed = core.pdfEmbed(id: id)!;
    expect(embed.original, isTrue);
    expect(embed.link, '../../Books/كتاب X.pdf');
    expect(embed.pages, [(2, 7)]);
    expect((embed.page, embed.zoom), (3, 2));
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('direct open follows the moved sibling only within the selected library', (tester) async {
    tester.view
      ..physicalSize = desktop
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final docs = Directory('${folder.path}/Docs')..createSync();
    final notes = Directory('${docs.path}/Canvelis')..createSync();
    final books = Directory('${docs.path}/Books')..createSync();
    final book = file().copySync('${books.path}/Book X.pdf');
    final canvas = File('${notes.path}/Notes.cnvl');
    core.addPdf(name: 'Book', original: true, link: '../Books/Book X.pdf', pages: [(2, 1)], rect: [300, 150, 540, 500]);
    final moved = Directory('${folder.path}/Moved');
    final store = SettingsStore(directory: '${folder.path}/device');
    await tester.runAsync(() async {
      await canvas.writeAsBytes(await core.saveDocument(canvasId: List.filled(16, 3)));
      docs.renameSync(moved.path);
      books.createSync(recursive: true);
      file('outline').copySync(book.path);
    });
    final relocated = '${moved.path}/Canvelis';
    Future<void> launch(String root) async {
      await tester.runAsync(() async {
        await store.save(DeviceSettings(canvasFolder: root));
        await openCanvasAtPath('$relocated/Notes.cnvl', settingsStore: store, journalDirectory: '${folder.path}/journal');
      });
      await tester.pump();
      await wait(tester);
    }

    await launch(relocated);
    expect(find.text('Canvelis can’t find “Book X.pdf”. It may have been moved or renamed.'), findsOneWidget);
    await close(tester);
    await launch(moved.path);
    final view = tester.widget<PdfPagesView>(find.byType(PdfPagesView));
    expect(view.reading.pdf.path, '${moved.path}/Books/Book X.pdf');
    await close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('a relocated canvas opens only the exact relative book in its library', (tester) async {
    final notes = Directory('${folder.path}/Term')..createSync();
    final books = Directory('${folder.path}/Books')..createSync();
    final picked = file().copySync('${books.path}/Book X.pdf');
    final namesake = file().copySync('${notes.path}/Book X.pdf');
    final before = picked.readAsBytesSync();
    core.addPdf(name: 'Title', original: true, link: '../Books/Book X.pdf',
        pages: [(2, 7)], rect: [300, 150, 540, 500]);
    final canvas = '${notes.path}/Notes.cnvl';
    await open(tester, canvasPath: canvas, pdfTool: PdfTool.canvas);
    final view = tester.widget<PdfPagesView>(find.byType(PdfPagesView));
    expect(view.reading.pdf.path, picked.path);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await draw(tester, tester.getRect(find.byType(PdfPagesView)));
    expect(picked.lengthSync(), greaterThan(before.length));
    expect(namesake.readAsBytesSync(), before);
    expect(file().readAsBytesSync(), before);
    await close(tester);
    picked.deleteSync();
    await open(tester, canvasPath: canvas);
    expect(find.text('Canvelis can’t find “Book X.pdf”. It may have been moved or renamed.'), findsOneWidget);
    await close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('a locked PDF opens with its password, asks again for a wrong one, and keeps neither', (tester) async {
    File('test/fixtures/pdf/locked_aes.pdf').copySync(file('locked').path);
    add(link: 'locked.pdf', pages: [(0, 1)]);
    await open(tester, pdfTool: PdfTool.canvas);
    final password = find.byKey(const ValueKey('pdf-password'));
    await tester.enterText(password, 'wrong');
    await tester.tap(find.text('Open'));
    await wait(tester);
    expect(find.text("That password didn't work."), findsOneWidget);
    await tester.enterText(password, 'open');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await wait(tester);
    expect(find.byType(PdfPagesView), findsOneWidget);
    await close(tester);
    await open(tester, pdfTool: PdfTool.canvas);
    expect(password, findsOneWidget);
    await close(tester);
  });

  for (final mode in ['original', 'copy', 'replacement', 'same reader']) {
    testWidgets('Try again after a short write saves one mark and checks replacement ($mode)', (tester) async {
      final canvas = '${folder.path}/Notes.cnvl';
      final replaced = mode == 'replacement';
      if (mode == 'copy') {
        add(link: 'reading.pdf', pages: [(2, 1)]);
      } else {
        core.addPdf(name: 'Book', original: true, link: 'PDFs/reading.pdf', pages: [(2, 1)], rect: [300, 150, 540, 500]);
      }
      final before = file().readAsBytesSync();
      file().setLastModifiedSync(DateTime.utc(2025));
      final initial = file().statSync().modified;
      await open(tester, canvasPath: canvas, pdfTool: PdfTool.canvas);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      final windows = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      await tester.runAsync(() => failNextPdfAppend(file().path));
      try {
        await draw(tester, tester.getRect(find.byType(PdfPagesView)));
      } finally {
        await tester.runAsync(clearPdfFault);
      }
      expect(find.text("Your marks aren't saved yet"), findsOneWidget);
      expect(file().readAsBytesSync(), before);
      expect(file().statSync().modified, isNot(initial));
      expect(windows.unsaved, isTrue);
      final current = replaced ? replaceReading('B') : before;
      if (mode == 'same reader') {
        await tester.tap(find.text('Not now'));
        await wait(tester);
        final saving = windows.save();
        await wait(tester);
        await saving;
      } else {
        await tester.tap(find.text('Try again'));
      }
      await wait(tester, 100);
      if (replaced) {
        expect(file().readAsBytesSync(), current);
        expect(windows.unsaved, isTrue);
        expect(find.text('This PDF has changed'), findsOneWidget);
        await tester.tap(find.text('Add my marks'));
        await wait(tester, 100);
      }
      expect(find.byType(AlertDialog), findsNothing);
      expect(windows.unsaved, isFalse);
      expect(file().readAsBytesSync().sublist(0, current.length), current);
      final mark = (await marksIn(tester, 2)).single;
      expect(mark, isA<PdfInkMark>());
      final saved = file().readAsBytesSync();
      await close(tester);
      await open(tester, canvasPath: canvas);
      await wait(tester, 80);
      expect(find.byType(PdfPagesView), findsOneWidget);
      expect((await marksIn(tester, 2)).single.id, mark.id);
      expect(file().readAsBytesSync(), saved);
      await close(tester);
    }, skip: !Platform.isLinux);
  }

  for (final keep in [true, false]) {
    testWidgets('a PDF changed elsewhere ${keep ? 'takes' : 'drops'} the new marks only when asked', (tester) async {
      add(link: 'reading.pdf', pages: [(2, 7)]);
      final page = await openToDraw(tester);
      final other = [...file().readAsBytesSync(), ...'\n% other app\n'.codeUnits];
      file().writeAsBytesSync(other);
      await draw(tester, page);
      expect(find.text('This PDF has changed'), findsOneWidget);
      expect(file().readAsBytesSync(), other);
      await tester.tap(find.text(keep ? 'Add my marks' : 'Drop my marks'));
      await wait(tester, 100);
      expect(find.byType(AlertDialog), findsNothing);
      expect(file().readAsBytesSync().sublist(0, other.length), other);
      expect(await marksIn(tester, 2), hasLength(keep ? 1 : 0));
      await undo(tester);
      await wait(tester, 80);
      expect(await marksIn(tester, 2), isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
      await draw(tester, page, down: 60);
      expect(await marksIn(tester, 2), hasLength(1));
      await close(tester);
    });
  }

  testWidgets('a PDF that cannot take marks safely offers to keep them in the canvas', (tester) async {
    File('test/fixtures/pdf/broken_xref.pdf').copySync(file().path);
    final original = file().readAsBytesSync();
    final id = add(link: 'reading.pdf', pages: [(0, 1)]);
    final page = await openToDraw(tester);
    await draw(tester, page);
    await tester.tap(find.text('Keep them in the canvas'));
    await wait(tester, 40);
    expect(core.pdfMarks(id: id), hasLength(1));
    expect(core.pdfEmbed(id: id)!.marksStay, isTrue);
    await draw(tester, page, down: 60);
    expect(core.pdfMarks(id: id), hasLength(2));
    expect(find.byType(AlertDialog), findsNothing);
    expect(file().readAsBytesSync(), original);
    await close(tester);
  });

  for (final (scope, mode) in [
    for (final scope in ['library', 'picked'])
      for (final mode in ['stable', 'replacement', 'revoked', 'symlink']) (scope, mode),
    ('library', 'revoked then idle'),
  ]) {
    testWidgets('Make a copy rechecks the linked original before recovering marks ($scope, $mode)', (tester) async {
      final root = Directory('${folder.path}/Docs')..createSync();
      final notes = Directory('${root.path}/Canvelis')..createSync();
      final books = Directory('${root.path}/Books')..createSync();
      final library = scope == 'picked' ? notes.path : root.path;
      final copies = Directory(CanvasFolder.pdfFolder(library))..createSync();
      final source = file().copySync('${books.path}/Book X.pdf');
      final original = source.readAsBytesSync();
      final outside = source.copySync('${folder.path}/Private.pdf');
      expect(Process.runSync('touch', ['-r', source.path, outside.path]).exitCode, 0);
      const link = '../Books/Book X.pdf';
      final id = core.addPdf(name: 'Book', original: true, link: link, pages: [(2, 1)], rect: [300, 150, 540, 500])!;
      final canvas = '${notes.path}/Notes.cnvl';
      final settings = DeviceSettings(canvasFolder: library, defaultPdfTool: PdfTool.canvas);
      await open(tester, canvasPath: canvas, settings: settings);
      if (scope == 'picked') {
        pick(tester, source.path);
        await tester.tap(find.text('Find file'));
        await wait(tester, 55);
        expect(core.pdfEmbed(id: id)!.link, link);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      expect(Process.runSync('chmod', ['444', source.path]).exitCode, 0);
      await draw(tester, tester.getRect(find.byType(PdfPagesView)));
      final windows = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      expect(find.text('Make a copy'), findsOneWidget);
      final parked = File('${books.path}/parked.pdf');
      if (mode == 'replacement' || mode == 'symlink') source.renameSync(parked.path);
      if (mode == 'replacement') {
        final changed = String.fromCharCodes(original).replaceFirst('reading book', 'another book').codeUnits;
        expect(changed.length, original.length);
        expect(changed, isNot(original));
        source.writeAsBytesSync(changed);
        expect(Process.runSync('touch', ['-r', parked.path, source.path]).exitCode, 0);
        expect(source.statSync().modified, parked.statSync().modified);
      }
      if (mode == 'symlink') Link(source.path).createSync(outside.path);
      final pending = windows.readingOf(id)!.pdf.marks[2]!.single;
      final revoked = mode == 'revoked' || mode == 'revoked then idle';
      if (revoked) expect(Process.runSync('chmod', ['000', source.path]).exitCode, 0);
      await tester.tap(find.text('Make a copy'));
      if (mode != 'stable') {
        await wait(tester, 100);
        expect(copies.listSync(), isEmpty);
        expect(core.pdfEmbed(id: id)!.original, isTrue);
        expect(core.pdfEmbed(id: id)!.link, link);
        expect(windows.unsaved, isTrue);
        expect(outside.readAsBytesSync(), original);
        if (revoked) {
          expect(Process.runSync('chmod', ['444', source.path]).exitCode, 0);
        } else {
          if (mode == 'symlink') Link(source.path).deleteSync();
          parked.renameSync(source.path);
        }
        if (mode == 'revoked then idle') {
          expect(core.setFloatingEmbedState(id: id, state: core.FloatingState.minimized), isTrue);
          coreChanged(tester);
          await wait(tester);
          expect(windows.readingOf(id), isNull);
          await tester.pump(const Duration(seconds: 3));
          await wait(tester);
          expect(windows.unsaved, isTrue);
          expect(core.setFloatingEmbedState(id: id, state: core.FloatingState.open), isTrue);
          coreChanged(tester);
          await wait(tester);
          expect(windows.readingOf(id)!.pdf.marks[2]!.single.id, pending.id);
          expect(windows.unsaved, isTrue);
          expect(copies.listSync(), isEmpty);
        }
        windows.askAgain();
        final retry = windows.save();
        await wait(tester);
        await retry;
        await tester.tap(find.text('Make a copy'));
      }
      await pumpUntil(tester, () => !core.pdfEmbed(id: id)!.original);
      await wait(tester, 100);
      expect(windows.unsaved, isFalse);
      expect(source.readAsBytesSync(), original);
      expect(outside.readAsBytesSync(), original);
      final copy = File('${copies.path}/${core.pdfEmbed(id: id)!.link}');
      expect(copies.listSync().single.path, copy.path);
      expect(copy.readAsBytesSync().sublist(0, original.length), original);
      copy.copySync(file().path);
      final mark = (await marksIn(tester, 2)).single;
      expect(mark.id, pending.id);
      expect(mark, isA<PdfInkMark>());
      await close(tester);
      await open(tester, canvasPath: canvas, settings: settings);
      copy.copySync(file().path);
      expect((await marksIn(tester, 2)).single.id, mark.id);
      await close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('Make a copy preserves an annotated import and saves pending ink separately', (tester) async {
    final source = file().copySync('${folder.path}/Book.pdf');
    final original = source.readAsBytesSync();
    final home = '${folder.path}/PDFs';
    final imported = await tester.runAsync(() => core.copyPdf(source: source.path, folder: home));
    final name = imported!.fileName!;
    final first = add(link: name, pages: [(2, 1)]);
    await draw(tester, await openToDraw(tester));
    await close(tester);
    final annotated = File('$home/$name');
    final saved = annotated.readAsBytesSync();
    expect(saved.length, greaterThan(original.length));
    expect(saved.sublist(0, original.length), original);
    annotated.copySync(file().path);
    expect((await marksIn(tester, 2)).single, isA<PdfInkMark>());
    final occupied = annotated.copySync('${annotated.path.substring(0, annotated.path.length - 4)} 2.pdf');
    core.deleteEmbed(id: first);

    final id = core.addPdf(name: 'Book', original: true, link: source.path, pages: [(2, 1)], rect: [300, 150, 540, 500])!;
    final page = await openToDraw(tester);
    expect(Process.runSync('chmod', ['444', source.path]).exitCode, 0);
    await draw(tester, page, down: 40);
    final windows = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    final pending = windows.readingOf(id)!.pdf.marks[2]!.single;
    await tester.tap(find.text('Make a copy'));
    await pumpUntil(tester, () => !core.pdfEmbed(id: id)!.original);
    await wait(tester, 100);
    final link = core.pdfEmbed(id: id)!.link;
    expect(link, isNot(name));
    expect(windows.unsaved, isFalse);
    expect(annotated.readAsBytesSync(), saved);
    expect(occupied.readAsBytesSync(), saved);
    expect(source.readAsBytesSync(), original);
    final recovered = File('$home/$link');
    expect(recovered.readAsBytesSync().sublist(0, original.length), original);
    recovered.copySync(file().path);
    expect((await marksIn(tester, 2)).single.id, pending.id);
    final again = await tester.runAsync(() => core.copyPdf(source: source.path, folder: home));
    expect(again!.fileName, name);
    await close(tester);
  }, skip: !Platform.isLinux);

  for (final mode in ['read-only', 'owner read-only', 'colon', 'backslash', 'writable', 'revoked during verification']) {
    testWidgets('Make a copy with an existing import ($mode)', (tester) async {
      final revoke = mode == 'revoked during verification';
      final source = file().copySync('${folder.path}/Book.pdf');
      final original = source.readAsBytesSync();
      final copies = Directory('${folder.path}/PDFs');
      final imported = await tester.runAsync(() => core.copyPdf(source: source.path, folder: copies.path));
      final name = imported!.fileName!;
      final importedFile = File('${copies.path}/$name');
      final existing = switch (mode) {
        'colon' => importedFile.renameSync(importedFile.path.replaceFirst('Book ', 'Book:old ')),
        'backslash' => importedFile.renameSync(importedFile.path.replaceFirst('Book ', r'Book\old ')),
        _ => importedFile,
      };
      if (revoke) {
        final first = add(link: name, pages: [(2, 1)]);
        await draw(tester, await openToDraw(tester));
        await close(tester);
        core.deleteEmbed(id: first);
        expect(existing.lengthSync(), greaterThan(original.length));
      }
      final before = existing.readAsBytesSync();
      if (mode == 'read-only') expect(Process.runSync('chmod', ['444', existing.path]).exitCode, 0);
      if (mode == 'owner read-only') expect(Process.runSync('chmod', ['466', existing.path]).exitCode, 0);
      final permissions = existing.statSync().mode;
      final paths = copies.listSync().map((entry) => entry.path).toSet();
      final id = core.addPdf(name: 'Book', original: true, link: source.path, pages: [(2, 1)], rect: [300, 150, 540, 500])!;
      final page = await openToDraw(tester);
      expect(Process.runSync('chmod', ['444', source.path]).exitCode, 0);
      await draw(tester, page);
      final windows = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      final reader = windows.readingOf(id)!.pdf;
      final pending = reader.marks[2]!.single;
      if (mode == 'colon') {
        expect(() => windows.relink(source.path, link: existing.uri.pathSegments.last, original: false, pending: reader), throwsStateError);
        await wait(tester, 80);
        expect(core.pdfEmbed(id: id)!.original, isTrue);
        expect(windows.readingOf(id)!.pdf, same(reader));
        expect(windows.unsaved, isTrue);
        expect(existing.readAsBytesSync(), before);
      }
      if (revoke) {
        for (var attempt = 0; attempt < 3; attempt++) {
          await tester.runAsync(() => _revokeOnStamp(source.path, copies.path));
          try {
            await tester.tap(find.text('Make a copy'));
            await wait(tester, 100);
          } finally {
            await tester.runAsync(clearPdfFault);
          }
          expect(source.statSync().mode & 0x124, 0);
          expect(copies.listSync().map((entry) => entry.path).toSet(), paths);
          expect(existing.readAsBytesSync(), before);
          expect(core.pdfEmbed(id: id)!.original, isTrue);
          expect(windows.unsaved, isTrue);
          expect(windows.readingOf(id)!.pdf.marks[2]!.single.id, pending.id);
          expect(Process.runSync('chmod', ['444', source.path]).exitCode, 0);
          windows.askAgain();
          final retry = windows.save();
          await wait(tester);
          await retry;
        }
      }
      await tester.tap(find.text('Make a copy'));
      await pumpUntil(tester, () => !core.pdfEmbed(id: id)!.original);
      await wait(tester, 100);
      final recovered = File('${copies.path}/${core.pdfEmbed(id: id)!.link}');
      if (mode == 'writable') {
        expect(recovered.path, existing.path);
      } else {
        expect(recovered.path, isNot(existing.path));
        expect(existing.readAsBytesSync(), before);
        expect(existing.statSync().mode, permissions);
        if (mode == 'read-only') expect(existing.statSync().mode & 0x92, 0);
      }
      expect(copies.listSync().map((entry) => entry.path).toSet(), {...paths, recovered.path});
      expect(source.readAsBytesSync(), original);
      expect(windows.unsaved, isFalse);
      final saved = recovered.readAsBytesSync();
      await close(tester);
      await open(tester);
      await wait(tester, 80);
      final reopened = core.pdfEmbed(id: id)!;
      expect(reopened.original, isFalse);
      expect('${copies.path}/${reopened.link}', recovered.path);
      expect(tester.widget<PdfPagesView>(find.byType(PdfPagesView)).reading.pdf.path, recovered.path);
      expect(recovered.readAsBytesSync(), saved);
      if (mode != 'writable') expect(existing.readAsBytesSync(), before);
      recovered.copySync(file().path);
      expect((await marksIn(tester, 2)).single.id, pending.id);
      await close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('marks that cannot be written wait, and go into a copy when asked', (tester) async {
    final source = File('${folder.path}/book.pdf')..writeAsBytesSync(file().readAsBytesSync());
    final original = source.readAsBytesSync();
    file().deleteSync();
    final id = core.addPdf(name: 'Book', original: true, link: source.path, pages: [(2, 7)], rect: [300, 150, 540, 500])!;
    Process.runSync('chmod', ['444', source.path]);
    final page = await openToDraw(tester);
    await draw(tester, page);
    expect(find.text("Your marks aren't saved yet"), findsOneWidget);
    await tester.tap(find.text('Make a copy'));
    await pumpUntil(tester, () => !core.pdfEmbed(id: id)!.original);
    await wait(tester, 100);
    expect(find.byType(AlertDialog), findsNothing);
    final embed = core.pdfEmbed(id: id)!;
    expect(embed.original, isFalse);
    expect(embed.link, startsWith('book '));
    expect(source.readAsBytesSync(), original);
    File('${folder.path}/PDFs/${embed.link}').copySync(file().path);
    expect(await marksIn(tester, 2), hasLength(1));
    await close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('a PDF that goes missing while open keeps the last marks until it is found', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    final page = await openToDraw(tester);
    final moved = file().renameSync('${folder.path}/moved.pdf');
    await draw(tester, page);
    expect(find.text('Canvelis can’t find “reading.pdf”. It may have been moved or renamed.'), findsOneWidget);
    pick(tester, moved.path);
    await tester.tap(find.text('Find file'));
    await pumpUntil(tester, () => core.pdfEmbed(id: id)!.link != 'reading.pdf');
    await wait(tester, 100);
    File('${folder.path}/PDFs/${core.pdfEmbed(id: id)!.link}').copySync(file().path);
    expect(await marksIn(tester, 2), hasLength(1));
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('leaving with marks that cannot be saved asks first', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    var left = 0;
    tester.view
      ..physicalSize = desktop
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(inkLayer: false, settings: DeviceSettings(canvasFolder: folder.path, defaultPdfTool: PdfTool.canvas), onBack: () => left++),
    ));
    await wait(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    final page = tester.getRect(find.byType(PdfPagesView));
    Process.runSync('chmod', ['444', file().path]);
    await draw(tester, page);
    await tester.tap(find.text('Not now'));
    await wait(tester, 5);
    Future<void> back() async {
      await tester.tap(find.byTooltip('Back'));
      await wait(tester, 40);
    }

    await back();
    expect(left, 0);
    Process.runSync('chmod', ['644', file().path]);
    await tester.tap(find.text('Try again'));
    await wait(tester, 40);
    expect(left, 1);
    expect(await marksIn(tester, 2), hasLength(1));
    await close(tester);
  }, skip: !Platform.isLinux);
}

Future<void> _revokeOnStamp(String source, String home) => PdfWorker.shared.run<void>(() {
  IOOverrides.global = _RevokeOnStamp(source, home);
});

final class _RevokeOnStamp extends IOOverrides {
  _RevokeOnStamp(this.source, this.home);

  final String source;
  final String home;

  @override
  File createFile(String name) {
    if (name.startsWith('$home/') && name.endsWith('.pdf')) {
      IOOverrides.global = null;
      Process.runSync('chmod', ['000', source]);
    }
    return super.createFile(name);
  }
}
