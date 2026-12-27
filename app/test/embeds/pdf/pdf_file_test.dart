import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_marks_file.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';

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

void main() {
  late Directory folder;

  setUpAll(() => pdfiumPath = testPdfium);
  setUp(() => folder = Directory.systemTemp.createTempSync('canvelis-pdf'));
  tearDown(() => folder.deleteSync(recursive: true));

  String copy(String name) =>
      File('test/fixtures/pdf/$name.pdf').copySync('${folder.path}/$name.pdf').path;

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
    expect(calls, ['openPdf', 'closePdf', 'openPdf', 'closePdf']);
  });

  for (final maker in ['poppler', 'ghost']) {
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
