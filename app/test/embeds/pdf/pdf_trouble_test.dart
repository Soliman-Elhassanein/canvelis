import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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
    expect(find.textContaining("can't find this PDF"), findsOneWidget);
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
    expect(find.textContaining("can't find this PDF"), findsOneWidget);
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
