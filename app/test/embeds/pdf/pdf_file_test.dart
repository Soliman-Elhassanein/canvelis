import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/pdf_digest.dart';
import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_marks_file.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart' show Arena;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_short_write.dart';
import '../../support/pdfium.dart';

const _line = (left: 0.1, top: 0.1, right: 0.6, bottom: 0.15);
const _marks = <PdfMark>[
  PdfTextMark(id: 'highlight', color: 0xFFFFD63C, kind: PdfTextMarkKind.highlight, lines: [_line]),
  PdfTextMark(id: 'underline', color: 0xFFC0392B, kind: PdfTextMarkKind.underline, lines: [_line]),
  PdfTextMark(id: 'strike', color: 0xFFC0392B, kind: PdfTextMarkKind.strikeOut, lines: [_line]),
  PdfInkMark(id: 'ink', color: 0xFF2E5C9A, width: 0.006, strokes: [
    [(x: 0.1, y: 0.25), (x: 0.2, y: 0.2), (x: 0.3, y: 0.25)],
    [(x: 0.35, y: 0.25)],
  ]),
  PdfInkMark(id: 'marker', color: 0xFFF5C518, width: 0.04, highlighter: true, strokes: [
    [(x: 0.1, y: 0.4), (x: 0.6, y: 0.4)],
  ]),
  PdfNoteMark(id: 'note', color: 0xFFC98A00, at: (x: 0.7, y: 0.1), text: 'Ask in class: ملاحظة 🌊'),
];
final _ink = RemovePdfMark(1, _marks[3]);
final _all = [for (final mark in _marks) AddPdfMark(1, mark)];

const _saved = {
  'table': null,
  'packed': null,
  'linear': null,
  'annotated': null,
  'signed': null,
  'locked_rc4': null,
  'locked_aes': 'open',
};

class _MissingContext extends Arena {
  @override
  T using<T>(T resource, void Function(T) releaseCallback) {
    super.using(resource, releaseCallback);
    return nullptr.cast<Void>() as T;
  }
}

void main() {
  late Directory folder;

  setUpAll(() => pdfiumPath = testPdfium);
  setUp(() => folder = Directory.systemTemp.createTempSync('canvelis-pdf'));
  tearDown(() => folder.deleteSync(recursive: true));

  String copy(String name) =>
      File('test/fixtures/pdf/$name.pdf').copySync('${folder.path}/$name.pdf').path;

  test('publishing recovery leaves a competing destination intact', () {
    final staged = File(copy('reading'));
    final bytes = staged.readAsBytesSync();
    final target = File('${folder.path}/Book 2.pdf')..writeAsStringSync('another file');
    expect(publishPdfCopy(staged.path, target.path), isFalse);
    expect(target.readAsStringSync(), 'another file');
    expect(staged.readAsBytesSync(), bytes);
    final next = '${folder.path}/Book 3.pdf';
    expect(publishPdfCopy(staged.path, next), isTrue);
    expect(staged.existsSync(), isFalse);
    expect(File(next).readAsBytesSync(), bytes);
  });

  PdfSaveProblem? problemOf(void Function() save) {
    try {
      save();
      return null;
    } on PdfSaveFailed catch (failure) {
      return failure.problem;
    }
  }

  testWidgets('a persisted document URI reopens the original after a save', (tester) async {
    const uri = 'content://com.android.providers.downloads.documents/document/123';
    const channel = MethodChannel('canvelis/storage');
    final path = copy('reading');
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      expect(call.arguments, call.method == 'openPdf' ? uri : path);
      return call.method == 'openPdf' ? path : null;
    });
    await tester.runAsync(() async {
      await openPdf(uri);
      final change = AddPdfMark(2, _marks.last);
      await changePdf(uri, [change]);
      await savePdf(uri, [change]);
      await closePdf(uri);
      await openPdf(uri);
      expect((await readPdfMarks(uri, [2])).single.single.id, 'note');
      await closePdf(uri);
    });
    expect(calls, ['openPdf', 'openPdf', 'closePdf', 'closePdf', 'openPdf', 'closePdf']);
  });

  testWidgets('revoking a provider before autosave leaves the original untouched', (tester) async {
    const uri = 'content://provider/document/revoked.pdf';
    const channel = MethodChannel('canvelis/storage');
    final path = copy('reading');
    final before = File(path).readAsBytesSync();
    var granted = true;
    var open = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'closePdf') {
        open--;
        return null;
      }
      if (!granted) return null;
      open++;
      return path;
    });
    await tester.runAsync(() async {
      await openPdf(uri);
      try {
        final change = AddPdfMark(2, _marks.last);
        await changePdf(uri, [change]);
        granted = false;
        await expectLater(savePdf(uri, [change]), throwsA(isA<PdfSaveFailed>()));
      } finally {
        await closePdf(uri);
      }
    });
    expect(File(path).readAsBytesSync(), before);
    expect(open, 0);
  });

  test('native initialization failure still produces the same streamed SHA-256', () {
    final arena = _MissingContext();
    addTearDown(arena.releaseAll);
    final bytes = File(copy('reading')).readAsBytesSync();
    final digest = pdfDigest(arena);
    digest.add(bytes.sublist(0, 61));
    digest.add(bytes.sublist(61));
    expect(digest.finish(), sha256.convert(bytes).toString());
  });

  for (final edit in ['none', 'original', 'tail', 'append', 'matching prefix']) {
    test('a short write removes only our own partial PDF revision (outside edit $edit)', () {
      final path = copy('reading');
      final file = File(path);
      final before = file.readAsBytesSync();
      final stamp = pdfStamp(path);
      Uint8List? observed;
      final faulty = ShortWriteFile(file, (remaining) {
        final partial = file.readAsBytesSync();
        expect(partial.length, greaterThan(before.length));
        expect(remaining, isNotEmpty);
        switch (edit) {
          case 'original':
            partial[10] ^= 1;
            file.writeAsBytesSync(partial);
          case 'tail':
            partial.last ^= 1;
            file.writeAsBytesSync(partial);
          case 'append':
            file.writeAsBytesSync([1, 2, 3], mode: FileMode.append);
          case 'matching prefix':
            file.writeAsBytesSync(remaining, mode: FileMode.append);
        }
        observed = file.readAsBytesSync();
      });
      final problem = IOOverrides.runZoned(
        () => problemOf(() => savePdfMarks(path, _all, expected: stamp)),
        createFile: (name) => name == path ? faulty : Zone.root.run(() => File(name)),
      );
      expect(observed, isNotNull);
      expect(problem, PdfSaveProblem.cannotWrite);
      expect(file.readAsBytesSync(), edit == 'none' ? before : observed);
    }, skip: !Platform.isLinux);
  }

  for (final complete in [false, true]) {
    test('a late save cannot commit inside rollback and can retry afterwards (complete $complete)', () {
      final path = copy('reading');
      final file = File(path);
      final original = file.readAsBytesSync();
      final stamp = pdfStamp(path);
      const note = PdfNoteMark(id: 'canvelis-late', color: 0xffc98a42, at: (x: .5, y: .4), text: 'Late');
      const lateChanges = [AddPdfMark(2, note)];
      PdfSaveProblem? blocked;
      Uint8List? committed;
      final faulty = ShortWriteFile(file, (_) {}, complete: complete, beforeTruncate: () {
        blocked = Zone.root.run(() => problemOf(() {
          final saved = savePdfMarks(path, lateChanges, expected: pdfStamp(path));
          committed = file.readAsBytesSync();
          if (saved != pdfStamp(path)) throw StateError('Invalid second revision');
        }));
      });
      final problem = IOOverrides.runZoned(
        () => problemOf(() => savePdfMarks(path, _all, expected: stamp)),
        createFile: (name) => name == path ? faulty : Zone.root.run(() => File(name)),
      );
      expect(problem, PdfSaveProblem.cannotWrite);
      expect(file.readAsBytesSync(), committed ?? original);
      expect(blocked, PdfSaveProblem.cannotWrite);
      expect(committed, isNull);
      final saved = savePdfMarks(path, lateChanges, expected: pdfStamp(path));
      expect(saved, pdfStamp(path));
      expect(saved.length, greaterThan(original.length));
    }, skip: !Platform.isLinux);
  }

  test('a failed truncate releases recovery ownership for a later save', () {
    final path = copy('reading');
    final file = File(path);
    final stamp = pdfStamp(path);
    Uint8List? written;
    final faulty = ShortWriteFile(file, (_) {}, complete: true, beforeTruncate: () {
      written = file.readAsBytesSync();
      throw const FileSystemException('Simulated truncate failure');
    });
    final problem = IOOverrides.runZoned(
      () => problemOf(() => savePdfMarks(path, _all, expected: stamp)),
      createFile: (name) => name == path ? faulty : Zone.root.run(() => File(name)),
    );
    expect(problem, PdfSaveProblem.cannotWrite);
    expect(written, isNotNull);
    expect(file.readAsBytesSync(), written);
    final saved = savePdfMarks(path, [_ink], expected: pdfStamp(path));
    expect(saved, pdfStamp(path));
  }, skip: !Platform.isLinux);

  test('a PDF stamp covers every byte across chunk boundaries and saved revisions', () {
    final file = File(copy('reading'));
    file.writeAsBytesSync(List.filled(320 * 1024, 32), mode: FileMode.append);
    expect(pdfStamp(file.path).digest, sha256.convert(file.readAsBytesSync()).toString());
    final path = copy('table');
    final saved = savePdfMarks(path, _all, expected: pdfStamp(path));
    expect(saved.digest, sha256.convert(File(path).readAsBytesSync()).toString());
  });

  test('a reader and its stamp stay on one handle across a path replacement', () {
    final path = copy('reading');
    final expected = pdfStamp(path);
    final source = File(path).openSync();
    addTearDown(source.closeSync);
    final replacement = File(copy('outline'));
    replacement.writeAsBytesSync(List.filled(expected.length - replacement.lengthSync(), 32), mode: FileMode.append);
    expect(Process.runSync('touch', ['-r', path, replacement.path]).exitCode, 0);
    replacement.renameSync(path);
    final view = PdfFileView(source, expected.length, null);
    addTearDown(view.close);
    expect(pdfium.FPDF_GetPageCount(view.document), 12);
    expect(pdfHandleStamp(path, source), expected);
    expect(pdfStamp(path), isNot(expected));
    final before = File(path).readAsBytesSync();
    expect(problemOf(() => savePdfMarks(path, _all, expected: expected)), PdfSaveProblem.changedElsewhere);
    expect(File(path).readAsBytesSync(), before);
  }, skip: !Platform.isLinux);

  for (final redirect in [true, false]) {
    test('a portable save rechecks access after opening the writable file (redirect $redirect)', () {
      final path = copy('reading');
      final expected = pdfStamp(path);
      final before = File(path).readAsBytesSync();
      final moved = '${folder.path}/private.pdf';
      var checks = 0;
      final problem = IOOverrides.runZoned(
        () => problemOf(() => savePdfMarks(path, _all, expected: expected, portable: true)),
        statSync: (name) {
          final stat = Zone.root.run(() => FileStat.statSync(name));
          if (name == path && ++checks == 4) {
            if (redirect) {
              File(path).renameSync(moved);
              Link(path).createSync(moved);
            } else {
              expect(Process.runSync('chmod', ['444', path]).exitCode, 0);
            }
          }
          return stat;
        },
      );
      expect(checks, greaterThanOrEqualTo(4));
      expect(problem, isNotNull);
      expect(File(redirect ? moved : path).readAsBytesSync(), before);
    }, skip: !Platform.isLinux);
  }

  for (final concurrent in [false, true]) {
    test('a failed post-write check only rolls back its own revision (concurrent $concurrent)', () {
      final path = copy('reading');
      final file = File(path);
      final before = file.readAsBytesSync();
      final stamp = pdfStamp(path);
      Uint8List? edited;
      var injected = false;
      final problem = IOOverrides.runZoned(
        () => problemOf(() => savePdfMarks(path, _all, expected: stamp)),
        statSync: (name) {
          if (name == path && !injected && file.lengthSync() > stamp.length) {
            injected = true;
            if (concurrent) {
              const note = PdfNoteMark(id: 'other', color: 0xffc98a42, at: (x: .3, y: .4), text: 'Other writer');
              savePdfMarks(path, const [AddPdfMark(2, note)], expected: pdfStamp(path));
              edited = file.readAsBytesSync();
            }
            throw const FileSystemException('verification failed');
          }
          return Zone.root.run(() => FileStat.statSync(name));
        },
      );
      expect(injected, isTrue);
      expect(edited != null, concurrent);
      expect(problem, isNotNull);
      expect(file.readAsBytesSync(), edited ?? before);
    }, skip: !Platform.isLinux);
  }

  test('replacing a relative original with a symlink cannot redirect saved marks', () async {
    final path = copy('reading');
    await openPdf(path, portable: true);
    addTearDown(() => closePdf(path));
    final change = AddPdfMark(2, _marks.last);
    await changePdf(path, [change]);
    final moved = File(path).renameSync('${folder.path}/moved.pdf');
    final before = moved.readAsBytesSync();
    Link(path).createSync(moved.path);
    await expectLater(savePdf(path, [change]), throwsA(isA<PdfSaveFailed>()));
    expect(moved.readAsBytesSync(), before);
  }, skip: !Platform.isLinux);

  test('saving our ink with a foreign removal leaves a shared annotation array alone', () async {
    final path = copy('thread');
    await openPdf(path);
    addTearDown(() => closePdf(path));
    final note = (await readPdfMarks(path, [0])).single.whereType<PdfNoteMark>().first;
    const ink = PdfInkMark(id: 'canvelis-new', color: 0xFFFF0000, width: .02, strokes: [
      [(x: .1, y: .1), (x: .3, y: .4)],
    ]);
    const add = AddPdfMark(0, ink);
    final remove = RemovePdfMark(0, note);
    await changePdf(path, [add]);
    await changePdf(path, [remove]);
    await savePdf(path, [add, remove]);
    await closePdf(path);
    await openPdf(path);
    final [page, other] = await readPdfMarks(path, [0, 1]);
    expect(page.whereType<PdfNoteMark>(), isEmpty);
    expect(page.whereType<PdfInkMark>(), hasLength(2));
    expect(other, hasLength(4));
  });

  test('a packed page with a shared array keeps the other page intact through delete and undo', () async {
    final path = copy('thread');
    await openPdf(path);
    addTearDown(() => closePdf(path));
    final original = (await readPdfMarks(path, [1])).single;
    final remove = RemovePdfMark(1, original.whereType<PdfNoteMark>().first);
    expect(remove.mark.origin!.page, 4);
    for (final change in [remove, remove.undone]) {
      await changePdf(path, [change]);
      await savePdf(path, [change]);
      await closePdf(path);
      await openPdf(path);
      final [other, page] = await readPdfMarks(path, [0, 1]);
      expect(other, hasLength(4));
      expect(page.whereType<PdfNoteMark>(), hasLength(change is RemovePdfMark ? 0 : 2));
      expect(page.whereType<PdfInkMark>().single.origin!.group, {10});
    }
  });

  test('remove a note thread only from its page and restore the same references', () async {
    final path = copy('thread');
    final file = File(path);
    final original = file.readAsBytesSync();
    await openPdf(path);
    addTearDown(() => closePdf(path));
    Future<List<PdfMark>> marks(int page) async => (await readPdfMarks(path, [page])).single;
    final note = (await marks(0)).whereType<PdfNoteMark>().first;
    expect(note.origin!.group, {6, 7, 8});
    const area = (page: 0, pageWidth: 300, pageHeight: 300, left: 0, top: 0, width: 300, height: 300);
    final before = await renderPdf(path, area);
    final remove = RemovePdfMark(0, note);
    await changePdf(path, [remove]);
    expect(await renderPdf(path, area, overlayNotes: true), isNot(equals(before)));
    expect((await marks(0)).whereType<PdfNoteMark>(), isEmpty);
    expect((await marks(1)).whereType<PdfNoteMark>(), hasLength(2));
    await savePdf(path, [remove]);
    final after = file.readAsBytesSync();
    expect(after.take(original.length), original);
    expect(String.fromCharCodes(after.skip(original.length)), contains('/Annots [9 0 R 10 0 R 11 0 R]'));
    await closePdf(path);
    await openPdf(path);
    expect((await readPdfLinks(path, [0])).single.single.address.toString(), 'https://example.org/');
    expect((await marks(0)).whereType<PdfNoteMark>(), isEmpty);
    await changePdf(path, [remove.undone]);
    expect(await renderPdf(path, area), before);
    await savePdf(path, [remove.undone]);
    final restored = file.readAsBytesSync();
    expect(restored.take(after.length), after);
    expect(String.fromCharCodes(restored.skip(after.length)), contains('/Annots [6 0 R 7 0 R 8 0 R 9 0 R 10 0 R 11 0 R]'));
    final appended = String.fromCharCodes(restored.skip(original.length));
    expect(appended, isNot(contains('/Subtype')));
    expect(RegExp(r'^6 0 obj', multiLine: true).hasMatch(appended), isFalse);
    expect((await marks(0)).whereType<PdfNoteMark>().first.origin!.group, {6, 7, 8});
  });

  for (final maker in ['poppler', 'ghost']) {
    test('delete and restore original marks from $maker', () async {
      final path = copy(maker);
      await openPdf(path);
      addTearDown(() => closePdf(path));
      Future<List<PdfMark>> marks() async => (await readPdfMarks(path, [0])).single;
      final original = await marks();
      expect(original.map((m) => m.id).toSet(), hasLength(original.length));
      final changes = [for (final mark in original) RemovePdfMark(0, mark)];
      await changePdf(path, changes);
      expect(await marks(), isEmpty);
      await savePdf(path, changes);
      await closePdf(path);
      await openPdf(path);
      expect(await marks(), isEmpty);
      await changePdf(path, undoneChanges(changes));
      await savePdf(path, undoneChanges(changes));
      await closePdf(path);
      await openPdf(path);
      expect((await marks()).map((m) => m.id), original.map((m) => m.id));
    });

    test('the reader shows text marks and reads the note from $maker', () async {
      final path = copy(maker);
      await openPdf(path);
      addTearDown(() => closePdf(path));
      final marks = (await readPdfMarks(path, [0])).single;
      expect(marks.whereType<PdfTextMark>().map((mark) => mark.kind), PdfTextMarkKind.values);
      expect(marks.whereType<PdfNoteMark>().single.text, 'Check this point');
      expect(marks.any((mark) => mark.ours), isFalse);
      const area = (page: 0, pageWidth: 300, pageHeight: 300, left: 0, top: 0, width: 300, height: 300);
      final pixels = await renderPdf(path, area, overlayNotes: true);
      final counts = [
        for (final y in [75, 125, 175, 225])
          pixels.sublist(y * 1200, (y + 30) * 1200).where((value) => value < 250).length,
      ];
      expect(counts, everyElement(greaterThan(0)));
    });
  }

  test('viewer raster leaves our note to the overlay and restores the PDF for other readers', () async {
    final path = copy('reading');
    const area = (page: 2, pageWidth: 440, pageHeight: 600, left: 0, top: 0, width: 440, height: 600);
    const own = PdfNoteMark(id: 'canvelis-test', color: 0xFFC98A00, at: (x: .5, y: .5), text: 'Here');
    await openPdf(path);
    final blank = await renderPdf(path, area);
    final foreign = AddPdfMark(2, _marks.last);
    await changePdf(path, [foreign]);
    final other = await renderPdf(path, area);
    expect(other, isNot(equals(blank)));
    const added = AddPdfMark(2, own);
    await changePdf(path, [added]);
    final both = await renderPdf(path, area);
    expect(both, isNot(equals(other)));
    expect(await renderPdf(path, area, overlayNotes: true), other);
    expect(await renderPdf(path, area), both);
    await savePdf(path, [foreign, added]);
    await closePdf(path);
    await openPdf(path);
    addTearDown(() => closePdf(path));
    expect((await readPdfMarks(path, [2])).single.map((mark) => mark.id), ['note', own.id]);
    expect(await renderPdf(path, area), both);
  });

  for (final MapEntry(key: name, value: password) in _saved.entries) {
    test('marks are added after the untouched bytes of $name.pdf', () {
      final path = copy(name);
      final original = File(path).readAsBytesSync();
      final stamp = savePdfMarks(path, _all, expected: pdfStamp(path), password: password);
      final saved = File(path).readAsBytesSync();
      expect(stamp, pdfStamp(path));
      expect(Uint8List.sublistView(saved, 0, original.length), original);
      expect(saved.length - original.length, lessThan(5 * 1024));

      final second = savePdfMarks(path, [_ink], expected: stamp, password: password);
      expect(problemOf(() => savePdfMarks(path, [_ink], expected: second, password: password)),
          PdfSaveProblem.markRefused);
      savePdfMarks(path, [RemovePdfMark(1, _marks.last)], expected: second, password: password);
    });
  }

  test('a mark rewrites only its page and itself, even in a locked file', () {
    for (final MapEntry(key: name, value: password) in _saved.entries) {
      final path = copy(name);
      final original = File(path).lengthSync();
      savePdfMarks(path, [AddPdfMark(1, _marks.first)], expected: pdfStamp(path), password: password);
      final added = String.fromCharCodes(File(path).readAsBytesSync().sublist(original));
      final objects = RegExp(r'^\d+ 0 obj(?!\s*<</Type /XRef)', multiLine: true).allMatches(added);
      expect(objects.length, 3, reason: name);
    }
  });

  test('a save cut short leaves a file that still takes marks', () {
    for (final name in ['table', 'packed', 'linear']) {
      final path = copy(name);
      final before = pdfStamp(path).length;
      savePdfMarks(path, _all, expected: pdfStamp(path));
      final whole = File(path).readAsBytesSync();
      for (var length = before; length < whole.length; length += 37) {
        File(path).writeAsBytesSync(Uint8List.sublistView(whole, 0, length));
        savePdfMarks(path, [AddPdfMark(1, _marks.first)], expected: pdfStamp(path));
      }
    }
  });

  test('an equal-size edit with the original timestamp cannot receive a stale write', () {
    final path = copy('reading');
    final file = File(path)..setLastModifiedSync(DateTime.utc(2025));
    final stamp = pdfStamp(path);
    final changed = file.readAsBytesSync();
    final offset = String.fromCharCodes(changed).indexOf('reading book');
    expect(offset, greaterThan(0));
    changed[offset] = 'B'.codeUnitAt(0);
    file.writeAsBytesSync(changed);
    file.setLastModifiedSync(stamp.modified);
    expect(file.lengthSync(), stamp.length);
    expect(file.lastModifiedSync(), stamp.modified);
    expect(problemOf(() => savePdfMarks(path, _all, expected: stamp)), PdfSaveProblem.changedElsewhere);
    expect(file.readAsBytesSync(), changed);
  });

  test('a file another app changed is left alone', () {
    final path = copy('table');
    final stamp = pdfStamp(path);
    File(path).writeAsStringSync('\n', mode: FileMode.append);
    final changed = File(path).readAsBytesSync();
    expect(problemOf(() => savePdfMarks(path, _all, expected: stamp)), PdfSaveProblem.changedElsewhere);
    expect(File(path).readAsBytesSync(), changed);
  });

  test('a file that cannot take marks safely is left alone', () {
    for (final (name, problem) in [
      ('locked_aes', PdfSaveProblem.cannotOpen),
      ('broken_xref', PdfSaveProblem.cannotAppend),
      ('junk_before', PdfSaveProblem.cannotAppend),
      ('generation', PdfSaveProblem.cannotAppend),
    ]) {
      final path = copy(name);
      final original = File(path).readAsBytesSync();
      expect(problemOf(() => savePdfMarks(path, _all, expected: pdfStamp(path))), problem, reason: name);
      expect(File(path).readAsBytesSync(), original, reason: name);
    }
  });

  test('a mark on a missing page changes nothing', () {
    final path = copy('table');
    final original = File(path).readAsBytesSync();
    expect(problemOf(() => savePdfMarks(path, [AddPdfMark(9, _marks.first)], expected: pdfStamp(path))),
        PdfSaveProblem.markRefused);
    expect(File(path).readAsBytesSync(), original);
  });

  test('a PDF gives its page count and outline, even when the outline runs in a circle', () async {
    final book = await readPdfBook('test/fixtures/pdf/outline.pdf');
    expect(book.pageCount, 10);
    expect(book.headings, [
      (depth: 0, title: 'One', page: 0, midPage: false),
      (depth: 0, title: 'Two – ثانٍ', page: 2, midPage: false),
      (depth: 1, title: 'Two a', page: 2, midPage: false),
      (depth: 1, title: 'Two b', page: 3, midPage: true),
      (depth: 0, title: 'Site', page: null, midPage: false),
    ]);
    expect((await readPdfBook('test/fixtures/pdf/table.pdf')).headings, isEmpty);
  });

  test('marks read back where they were put, on upright, turned and cropped pages', () async {
    final path = copy('reading');
    for (final page in [0, 4, 5]) {
      savePdfMarks(path, [for (final mark in _marks) AddPdfMark(page, mark)], expected: pdfStamp(path));
    }
    final sizes = (await openPdf(path)).sizes;
    addTearDown(() => closePdf(path));
    final pages = await readPdfMarks(path, [0, 4, 5]);
    for (final (i, page) in [0, 4, 5].indexed) {
      expect(pages[i].map((mark) => mark.id), _marks.map((mark) => mark.id));
      for (final (read, put) in [for (final (j, mark) in pages[i].indexed) (mark, _marks[j])]) {
        final reason = '${put.id} on $page';
        expect(read.color, put.color, reason: reason);
        final (a, b) = (read.boundsOn(sizes[page]), put.boundsOn(sizes[page]));
        for (final (x, y) in [(a.left, b.left), (a.top, b.top), (a.right, b.right), (a.bottom, b.bottom)]) {
          expect(x, closeTo(y, 0.001), reason: reason);
        }
        if (read is PdfInkMark && put is PdfInkMark) {
          expect((read.highlighter, read.strokes.length), (put.highlighter, put.strokes.length));
          expect(read.width, closeTo(put.width, 0.0001));
        }
        if (read is PdfNoteMark && put is PdfNoteMark) expect(read.text, put.text);
      }
    }
  });

  test('a locked PDF and a file that is no PDF cannot be read', () async {
    await expectLater(readPdfBook('test/fixtures/pdf/locked_aes.pdf'), throwsA(isA<PdfNeedsPassword>()));
    await expectLater(readPdfBook('pubspec.yaml'), throwsA(isA<PdfSaveFailed>()));
  });
}
