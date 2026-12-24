
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/embeds/floating_layer.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/pdf_windows.dart';

void main() {
  setUpPdfWindows();

  testWidgets('a window scrolls its own pages, says the real page number and reopens there', (tester) async {
    final id = add();
    await open(tester);
    expect(find.text('Page 3'), findsOneWidget);
    final view = core.zoomReadout();
    final undo = core.canUndo();
    await wheel(tester, tester.getCenter(window(id)), 900);
    expect(find.text('Page 4'), findsOneWidget);
    expect(core.zoomReadout(), view);
    expect(core.canUndo(), undo);
    final read = core.pdfEmbed(id: id)!;
    expect(read.page, 3);
    await close(tester);
    await open(tester);
    expect(find.text('Page 4'), findsOneWidget);
    await close(tester);
  });

  testWidgets('select drags over words, copies them and lets go on Escape and on the next press', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    final copied = <String>[];
    final offered = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
        return null;
      })
      ..setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'), (call) async {
        if (call.method == 'selectText') offered.add(call.arguments as String);
        return null;
      });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(SystemChannels.platform, null)
      ..setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'), null));
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await wait(tester, 3);
    final page = tester.getRect(find.byType(PdfPagesView));
    final popup = find.byKey(const ValueKey('pdf-popup'));

    await tester.dragFrom(page.topLeft + const Offset(60, 40), const Offset(300, 60), kind: PointerDeviceKind.mouse);
    await wait(tester);
    expect(popup, findsOneWidget);
    expect(find.byTooltip('Speak aloud'), findsNothing);
    await tester.tap(find.descendant(of: popup, matching: find.byType(IconButton)).first);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await wait(tester, 3);
    expect(offered, hasLength(1));
    expect(offered.single, isNotEmpty);
    expect(copied, [offered.single, offered.single]);
    expect(core.pdfEmbed(id: id)!.down, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await wait(tester, 3);
    expect(popup, findsNothing);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('holding a finger on a word selects it with any tool, and a tap lets go', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final page = tester.getRect(find.byType(PdfPagesView));
    final popup = find.byKey(const ValueKey('pdf-popup'));
    final finger = await tester.startGesture(page.topLeft + const Offset(80, 60));
    await wait(tester, 40);
    await finger.up();
    await wait(tester, 10);
    expect(popup, findsOneWidget);
    expect(core.pdfEmbed(id: id)!.down, 0);
    await tester.tapAt(page.bottomLeft + const Offset(100, -60));
    await wait(tester, 3);
    expect(popup, findsNothing);
    await close(tester);
  });

  testWidgets('marks on text and pen strokes go into the PDF, undo in order with the canvas, and leave with the eraser',
      (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    final original = file().readAsBytesSync();
    await open(tester);
    final page = tester.getRect(find.byType(PdfPagesView));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Highlight'));
    await wait(tester);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.dragFrom(page.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester);
    await tester.dragFrom(const Offset(120, 400), const Offset(80, 40), kind: PointerDeviceKind.mouse);
    await wait(tester, 100);
    final saved = file().readAsBytesSync();
    expect(saved.sublist(0, original.length), original);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark, PdfInkMark]);

    await undo(tester);
    await undo(tester);
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark]);
    await undo(tester, redo: true);
    await wait(tester, 100);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark, PdfInkMark]);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await tester.dragFrom(page.center + const Offset(40, -20), const Offset(0, 90), kind: PointerDeviceKind.stylus);
    await close(tester);
    await wait(tester, 40);
    expect((await marksIn(tester, 2)).map((mark) => mark.runtimeType), [PdfTextMark]);
  });

  testWidgets('marks kept in the canvas never touch the PDF, and the bar has no switch for it', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    final original = file().readAsBytesSync();
    core.keepPdfMarksInCanvas(id: id, stay: true);
    await open(tester);
    expect(find.byTooltip('Where marks are saved'), findsNothing);
    final page = tester.getRect(find.byType(PdfPagesView));
    await tester.dragFrom(page.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Add note'));
    await wait(tester, 5);
    await tester.enterText(find.byKey(const ValueKey('pdf-note')), 'Ask in class');
    await tester.tap(find.text('Done'));
    await wait(tester, 100);
    expect(core.pdfMarks(id: id).map((mark) => (mark.page, mark.kind, mark.text)),
        [(2, core.PdfMarkKind.pen, ''), (2, core.PdfMarkKind.note, 'Ask in class')]);

    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester, 3);
    await tester.tap(find.text('Marks'));
    await wait(tester);
    expect(find.text('Drawing · page 3 · Canvelis'), findsOneWidget);
    expect(find.text('Note · page 3 · Canvelis'), findsOneWidget);
    await undo(tester);
    expect(find.text('Note · page 3 · Canvelis'), findsNothing);
    expect(core.pdfMarks(id: id), hasLength(1));
    await close(tester);
    await wait(tester, 20);
    expect(file().readAsBytesSync(), original);
    await open(tester);
    expect(core.pdfEmbed(id: id)!.marksStay, isTrue);
    await close(tester);
  });

  testWidgets('reading aloud says the selection or carries on through the chosen pages, and pauses and stops', (tester) async {
    const channel = MethodChannel('canvelis/speech');
    final messenger = tester.binding.defaultBinaryMessenger;
    final said = <String>[];
    var id = 0;
    var stops = 0;
    var works = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'stop') {
        stops++;
        return null;
      }
      final arguments = call.arguments as Map;
      id = arguments['id'] as int;
      if (works) said.add(arguments['text'] as String);
      return works;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> end([int? which]) async {
      await messenger.handlePlatformMessage(channel.name,
          channel.codec.encodeMethodCall(MethodCall('ended', [which ?? id, true])), (_) {});
      await wait(tester, 5);
    }

    add(link: 'reading.pdf', pages: [(2, 2)]);
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    final page = tester.getRect(find.byType(PdfPagesView));
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Speak aloud'));
    await wait(tester, 5);
    expect(find.text('Reading page 3'), findsOneWidget);
    expect(find.byKey(const ValueKey('pdf-popup')), findsNothing);
    for (var i = 0; i < 20 && find.text('Reading page 3').evaluate().isNotEmpty; i++) {
      await end();
    }
    expect(find.textContaining('Reading page'), findsNothing);
    final selection = said.join(' ');
    said.clear();

    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Read from here'));
    await wait(tester, 5);
    await tester.tap(find.byTooltip('Pause'));
    await wait(tester, 3);
    expect(find.text('Paused on page 3'), findsOneWidget);
    final before = stops;
    await end();
    expect(said, hasLength(1));
    await tester.tap(find.byTooltip('Carry on reading'));
    await wait(tester, 5);
    expect(said, [said.first, said.first]);
    await end(id - 1);
    expect(said, hasLength(2));
    final pages = <String>{};
    for (var i = 0; i < 60 && find.textContaining('Reading page').evaluate().isNotEmpty; i++) {
      pages.add(tester.widget<Text>(find.textContaining('Reading page')).data!);
      await end();
    }
    expect(pages, {'Reading page 3', 'Reading page 4'});
    expect(said.join(' ').length, greaterThan(selection.length));
    expect(said.last, isNot(contains('Page 5')));
    expect(stops, greaterThan(before));

    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Read from here'));
    await wait(tester, 5);
    await tester.tap(find.byTooltip('Stop reading'));
    await wait(tester, 5);
    expect(find.textContaining('Reading page'), findsNothing);

    works = false;
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Speak aloud'));
    await wait(tester, 5);
    expect(find.textContaining('no voice'), findsOneWidget);
    expect(find.textContaining('Reading page'), findsNothing);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('a note opens again from its marker, changes, and goes when it is emptied', (tester) async {
    add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final page = tester.getRect(find.byType(PdfPagesView));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await selectSome(tester, page);
    await tester.tap(find.byTooltip('Add note'));
    await wait(tester, 5);
    await tester.enterText(find.byKey(const ValueKey('pdf-note')), 'First');
    await tester.tap(find.text('Done'));
    await wait(tester, 100);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'PDF pages');
    final note = (await marksIn(tester, 2)).single as PdfNoteMark;
    expect(note.text, 'First');

    final sheet = page.deflate(10);
    final marker = Offset(sheet.left + (note.at.x + 0.02) * sheet.width, sheet.top + note.at.y * sheet.width * 600 / 440 + 10);
    for (final (typed, left) in [('Second', ['Second']), ('  ', <String>[])]) {
      await tester.tapAt(marker, kind: PointerDeviceKind.touch);
      await wait(tester, 5);
      await tester.enterText(find.byKey(const ValueKey('pdf-note')), typed);
      await tester.tap(find.text('Done'));
      await wait(tester, 100);
      expect((await marksIn(tester, 2)).cast<PdfNoteMark>().map((mark) => mark.text), left);
    }
    await close(tester);
  });

  testWidgets('going to a page lands on the nearest chosen one', (tester) async {
    final id = add();
    await open(tester);
    for (final (typed, page) in [('6', 5), ('999', 6), ('1', 2)]) {
      await tester.tap(find.byKey(const ValueKey('pdf-page')));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('pdf-page-field')), typed);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await wait(tester);
      expect(core.pdfEmbed(id: id)!.page, page, reason: typed);
    }
    await close(tester);
  });

  testWidgets('dragging a page scrolls it and only the grip moves the window', (tester) async {
    final id = add();
    await open(tester);
    final before = tester.getRect(window(id));
    await tester.dragFrom(before.center, const Offset(30, -200), kind: PointerDeviceKind.touch);
    await wait(tester);
    expect(tester.getRect(window(id)), before);
    expect(core.pdfEmbed(id: id)!.down, greaterThan(0.1));
    await tester.dragFrom(tester.getCenter(find.byKey(ValueKey('floating-grip-$id'))), const Offset(40, 30),
        kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(tester.getRect(window(id)), before.shift(const Offset(40, 30)));
    await close(tester);
  });

  testWidgets('width and height change on their own', (tester) async {
    final id = add();
    await open(tester);
    final before = tester.getRect(window(id));
    await tester.dragFrom(before.bottomRight - const Offset(10, 10), const Offset(200, -100), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    final after = tester.getRect(window(id));
    expect(after.size, Size(before.width + 200, before.height - 100));
    await tester.dragFrom(after.bottomRight - const Offset(10, 10), const Offset(-900, -900), kind: PointerDeviceKind.mouse);
    await wait(tester, 3);
    expect(tester.getRect(window(id)).size, embedWindowMin);
    await close(tester);
  });

  testWidgets('the lower left corner scales a window and keeps its shape, its limits included', (tester) async {
    final id = add();
    await open(tester);
    final before = tester.getRect(window(id));
    final shape = before.width / before.height;
    Future<Rect> pull(Offset by) async {
      final from = tester.getRect(window(id)).bottomLeft + const Offset(10, -10);
      await tester.dragFrom(from, by, kind: PointerDeviceKind.mouse);
      await wait(tester, 3);
      final after = tester.getRect(window(id));
      expect(after.width / after.height, closeTo(shape, 1e-3));
      expect(after.topRight, offsetMoreOrLessEquals(before.topRight, epsilon: 0.01));
      return after;
    }

    final smaller = await pull(Offset(before.width / 10, -before.height / 10));
    expect(smaller.width, closeTo(before.width * 0.9, 0.01));
    expect((await pull(const Offset(-60, 0))).width, greaterThan(smaller.width));
    final biggest = await pull(const Offset(-3000, 3000));
    expect(biggest.width, greaterThan(before.width));
    final smallest = await pull(const Offset(3000, -3000));
    expect(smallest.width == embedWindowMin.width || smallest.height == embedWindowMin.height, isTrue);
    await close(tester);
  });

  testWidgets('a pinned window shows the same pages and floats back where it was', (tester) async {
    final id = add();
    await open(tester);
    await wheel(tester, tester.getCenter(window(id)), 900);
    final before = tester.getRect(window(id));
    final place = core.pdfEmbed(id: id)!;
    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('floating-grip-$id'))));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('floating-grip-$id'))));
    await wait(tester, 3);
    await tester.tap(find.byTooltip('Pin to canvas'));
    await wait(tester);
    expect(window(id), findsNothing);
    final frame = core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
    final pinned = frame.pinnedEmbeds.single;
    expect(pinned.pdf, isTrue);
    expect(pinned.rect[1], closeTo(before.top + 49, 0.01));
    expect(core.floatEmbed(id: id), isTrue);
    await wait(tester);
    expect(tester.getRect(window(id)), rectMoreOrLessEquals(before, epsilon: 0.01));
    expect((core.pdfEmbed(id: id)!.page, core.pdfEmbed(id: id)!.down), (place.page, place.down));
    await close(tester);
  });

  testWidgets('the contents list the chosen chapters and go to them, covering a narrow window until then', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester);
    expect(find.text('1 Memory'), findsNothing);
    expect(find.text('2 Caches'), findsOneWidget);
    await tester.tap(find.text('What to evict'));
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.page, 5);
    expect(find.text('2 Caches'), findsOneWidget);
    await close(tester);
    await open(tester, size: const Size(400, 800));
    await tester.tap(find.byTooltip('Contents and marks'));
    await wait(tester);
    await tester.tap(find.text('Writing back'));
    await wait(tester);
    expect(core.pdfEmbed(id: id)!.page, 7);
    expect(find.text('Writing back'), findsNothing);
    await close(tester);
  });

  testWidgets('search steps through the chosen pages and typing never reaches the canvas', (tester) async {
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    await open(tester);
    final tool = core.canUndo();
    await tester.tap(find.byTooltip('Search'));
    await wait(tester, 3);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await tester.enterText(find.byKey(const ValueKey('pdf-search-field')), 'evict');
    await wait(tester, 40);
    expect(find.text('1 of 8'), findsOneWidget);
    await tester.tap(find.byTooltip('Previous match'));
    await wait(tester);
    expect(find.text('8 of 8'), findsOneWidget);
    expect(core.pdfEmbed(id: id)!.page, greaterThan(6));
    await tester.enterText(find.byKey(const ValueKey('pdf-search-field')), 'Memory');
    await wait(tester, 40);
    expect(find.text('No matches'), findsOneWidget);
    await tester.tap(find.byTooltip('Close search'));
    await wait(tester, 3);
    expect(find.byKey(const ValueKey('pdf-page')), findsOneWidget);
    expect(core.canUndo(), tool);
    await close(tester);
  });
}
