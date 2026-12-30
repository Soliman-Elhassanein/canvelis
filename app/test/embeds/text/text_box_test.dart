import 'dart:math' as math;

import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/canvas/render/text_marks.dart';
import 'package:canvelis/screens/canvas_controls.dart' show SelectionActionBar;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

const everything = '# Title\n## Smaller heading\n### Smallest\nSome **bold**, *slanted*, ==highlighted== and ~~struck~~ words '
    'with `code` in a line that is long enough to wrap.\n- first\n- second\n  - deeper\n1. one\n2. two\n- [ ] to do\n- [x] done\n'
    '> A quoted line\n---\n```\nlet x = 1;\n  let y = 2;\n```\nA broken **mark stays, and so does \$x^2\$.\nمرحبا بالعالم **غامق**\n'
    '- قائمة';

const outside = Offset(1000, 650);

String get written => core.textEmbed(id: core.listEmbeds().single.id)!.text;

List<List<double>> breaks(TextBoxLayout layout) =>
    [for (final block in layout.blocks) [for (final line in block.painter.computeLineMetrics()) line.width]];

TextBoxLayout laidOut(core.EmbedFrame embed) {
  final content = core.textEmbed(id: embed.id)!;
  return TextBoxLayout(content.text, color: Color(content.color), size: content.size, width: embed.pageWidth);
}

void paperOf(int color) => core.newConfiguredCanvas(config: core.NewCanvasConfig(
  spaceKind: core.SpaceKind.infinite,
  pageWidthMm: 210,
  pageHeightMm: 297,
  infiniteZoom: true,
  defaultPaper: core.PaperSpecOut(pattern: core.PaperPattern.blank, paperColor: color, basePattern: core.PaperPattern.blank,
      spacingMm: 7, marginEnabled: false, marginMm: 25, lineColor: 0xFF888888, imageCoverFit: false),
  cover: const core.CoverSpecOut(hasCover: false, showTitle: false),
  assets: const [],
));

Future<core.EmbedFrame> write(WidgetTester tester, String text, {Offset at = const Offset(300, 200), Offset? to}) async {
  await key(tester, LogicalKeyboardKey.keyT);
  await press(tester, at, to: to);
  await type(tester, text);
  await key(tester, LogicalKeyboardKey.escape);
  await key(tester, LogicalKeyboardKey.keyS);
  return onlyText(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('T, a press and typing make a box that zooms with the canvas and is one undo step', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(core.canUndo(), isFalse, reason: 'nothing is on the canvas yet');
    await type(tester, 'The first line\nand one more');
    await key(tester, LogicalKeyboardKey.escape);
    expect(field, findsNothing);
    expect((written, core.selectionCount()), ('The first line\nand one more', 0));
    final before = onlyText(tester);
    expect((before.rect[0], before.rect[1]), (300, 184));
    expect(before.rect[2] / before.pageWidth, closeTo(1, 1e-6));
    core.zoomAt(x: 0, y: 0, factor: 2);
    expect(onlyText(tester).rect[2], closeTo(before.rect[2] * 2, 0.01));
    core.undo();
    expect((core.listEmbeds().length, core.canUndo()), (0, false));
  });

  testWidgets('an empty box goes away without an undo step', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    await type(tester, '  \n ');
    await press(tester, outside);
    expect((field.evaluate().length, core.listEmbeds().length, core.canUndo()), (0, 0, false));
  });

  testWidgets('a press outside ends typing, and the next one starts a new box', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    await type(tester, 'One');
    await press(tester, outside);
    expect((field.evaluate().length, core.listEmbeds().length), (0, 1));
    await press(tester, outside);
    expect(field, findsOneWidget);
    await press(tester, const Offset(310, 200));
    expect((field.evaluate().length, tester.widget<TextField>(field).controller!.text), (1, 'One'));
  });

  testWidgets('a drag sets a fixed width at 75% interface size too', (tester) async {
    await openCanvas(tester, uiScale: 0.75);
    await write(tester, 'Words that wrap in a narrow box', at: const Offset(300, 300), to: const Offset(420, 330));
    final box = onlyText(tester);
    expect(box.pageWidth, closeTo(120 / 0.75, 0.5));
    expect(box.rect[0], closeTo(300 / 0.75, 0.5));
    expect(core.textEmbed(id: box.id)!.wrap, 0);
    expect(breaks(laidOut(box)).single.length, greaterThan(1));
  });

  testWidgets('a drag to the left starts the box where the drag ends', (tester) async {
    await openCanvas(tester);
    final box = await write(tester, 'Words', at: const Offset(500, 300), to: const Offset(300, 330));
    expect((box.rect[0], box.pageWidth), (300, 200));
  });

  testWidgets('the box grows with the words, then wraps before the edge of the free canvas', (tester) async {
    await openCanvas(tester);
    final short = await write(tester, 'Hi');
    expect(short.pageWidth, lessThan(60));
    core.undo();
    final long = await write(tester, 'word ' * 60);
    expect(long.rect[0] + long.rect[2], lessThan(1280 - 50));
    expect(breaks(laidOut(long)).single.length, greaterThan(1));
  });

  testWidgets('a double press with Select and a press with Text change a box, in one undo step', (tester) async {
    await openCanvas(tester);
    await write(tester, 'Hello');
    await press(tester, outside);
    await press(tester, const Offset(310, 200), times: 2);
    expect(tester.widget<TextField>(field).controller!.text, 'Hello');
    await type(tester, 'Hello there');
    await type(tester, 'Hello there, you');
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, outside);
    await press(tester, outside);
    expect((field.evaluate().length, written), (0, 'Hello there, you'), reason: 'T while typing must not choose the Text tool');
    core.undo();
    expect(written, 'Hello');
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(310, 200));
    await type(tester, '');
    await press(tester, outside);
    expect(core.listEmbeds(), isEmpty);
    core.undo();
    expect(written, 'Hello');
  });

  for (final (words, tool) in [('Hi', LogicalKeyboardKey.keyS), ('A few more words here', LogicalKeyboardKey.keyS)]) {
    testWidgets('a double press anywhere on "$words" starts typing', (tester) async {
      await openCanvas(tester);
      await write(tester, words);
      await key(tester, tool);
      final box = onlyText(tester);
      final area = Rect.fromLTWH(box.rect[0], box.rect[1], box.rect[2], box.rect[3]);
      for (final (across, down) in [(0.5, 0.5), (0.05, 0.1), (0.95, 0.9), (0.05, 0.9), (0.95, 0.1)]) {
        await press(tester, outside);
        await press(tester, outside);
        await press(tester, Offset(area.left + area.width * across, area.top + area.height * down), times: 2);
        expect(field, findsOneWidget, reason: 'at $across, $down');
        await key(tester, LogicalKeyboardKey.escape);
        await press(tester, Offset(area.left + area.width * across, area.top + area.height * down), times: 2);
        expect(field, findsOneWidget, reason: 'when selected, at $across, $down');
      }
    });
  }

  for (final (name, tool, drawn) in [('pen', LogicalKeyboardKey.keyP, 2), ('shape', LogicalKeyboardKey.keyU, 0)]) {
    testWidgets('a mouse double press with the $name starts typing and leaves no dot, a stylus draws', (tester) async {
      await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
      await write(tester, 'A few more words here');
      await press(tester, outside);
      await press(tester, outside);
      final box = onlyText(tester);
      final at = Offset(box.rect[0] + 60, box.rect[1] + 15);
      await key(tester, tool);
      int count() => core.debugSessionStats().strokeCount.toInt();
      final strokes = count();
      await press(tester, at, times: 2, kind: PointerDeviceKind.stylus);
      expect(field, findsNothing);
      expect(count(), strokes + drawn);
      await press(tester, at, times: 2);
      expect(field, findsOneWidget);
      await press(tester, outside);
      expect(field, findsNothing);
      expect(count(), strokes + drawn, reason: 'clicking away only ends typing');
      await press(tester, at, times: 2);
      await key(tester, LogicalKeyboardKey.escape);
      expect(field, findsNothing);
      addText('Another box', at: const Offset(300, 450));
      coreChanged(tester);
      await frames(tester);
      await press(tester, at, times: 2);
      await press(tester, const Offset(320, 465), times: 2);
      expect(tester.widget<TextField>(field).controller!.text, 'Another box');
      expect(count(), strokes + drawn);
      await press(tester, outside);
      await press(tester, outside, to: outside + const Offset(80, 60));
      expect(count(), strokes + drawn + 1, reason: 'the $name is still in hand');
    });
  }

  testWidgets('typing starts where the words were pressed, past grey marks and line gaps', (tester) async {
    await openCanvas(tester);
    const words = '# Title\n\nOne **bold** word\n\n- first\n- second\n\nLast line';
    await write(tester, words);
    await key(tester, LogicalKeyboardKey.escape);
    for (final (part, into) in [('Title', 2), ('One', 0), ('bold', 2), (' word', 3), ('second', 4), ('Last line', 9)]) {
      await press(tester, outside);
      await press(tester, outside);
      final box = onlyText(tester);
      final layout = laidOut(box);
      final block = layout.blocks.firstWhere((block) => block.text.contains(part));
      final at = block.at + block.painter.getOffsetForCaret(TextPosition(offset: block.text.indexOf(part) + into), Rect.zero) +
          Offset(0, block.painter.height / 2);
      await press(tester, Offset(box.rect[0], box.rect[1]) + at, times: 2);
      expect(tester.widget<TextField>(field).controller!.selection, TextSelection.collapsed(offset: words.indexOf(part) + into), reason: part);
    }
  });

  testWidgets('undo and redo work inside the field while typing', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    await frames(tester, 10);
    await type(tester, 'One');
    await frames(tester, 10);
    await type(tester, 'One two');
    await frames(tester, 10);
    await tester.tap(find.byTooltip('Undo'));
    await frames(tester);
    expect(tester.widget<TextField>(field).controller!.text, 'One');
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(tester.widget<TextField>(field).controller!.text, '');
    await tester.tap(find.byTooltip('Redo'));
    await frames(tester);
    expect((tester.widget<TextField>(field).controller!.text, core.canUndo()), ('One', false));
  });

  testWidgets('Enter goes on with a list and ends it on an empty line', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    String text() => tester.widget<TextField>(field).controller!.text;
    for (final (start, next) in [
      ('- milk', '- milk\n- '),
      ('9. nine', '9. nine\n10. '),
      ('  * deep', '  * deep\n  * '),
      ('- [x] done', '- [x] done\n- [ ] '),
      ('- milk\n- ', '- milk\n'),
      ('1. one\n2. ', '1. one\n'),
      ('plain', 'plain\n'),
      ('```\n- code', '```\n- code\n- '),
      ('```\n- code\n```\nx', '```\n- code\n```\nx\n'),
    ]) {
      await type(tester, '');
      await type(tester, start);
      await type(tester, '$start\n');
      expect(text(), next, reason: start);
    }
  });

  testWidgets('a right corner drag wraps the text again and the height follows; the left corner keeps every break', (tester) async {
    await openCanvas(tester);
    final before = await write(tester, 'Some words that fit in one line at first');
    await press(tester, const Offset(310, 200));
    final right = tester.getCenter(find.byKey(ValueKey('pinned-resize-${before.id}')));
    await press(tester, right, to: right.translate(-before.rect[2] / 2, 0));
    final narrow = onlyText(tester);
    expect(narrow.pageWidth, closeTo(before.pageWidth / 2, 1));
    expect(narrow.rect[3], greaterThan(before.rect[3] * 1.5));
    expect(narrow.rect[3], closeTo(laidOut(narrow).box.height, 0.01));
    final left = tester.getCenter(find.byKey(ValueKey('pinned-scale-${before.id}')));
    await press(tester, left, to: left.translate(-100, 0));
    final large = onlyText(tester);
    expect(large.rect[2], greaterThan(narrow.rect[2] * 1.2));
    expect(large.pageWidth, narrow.pageWidth);
    expect(breaks(laidOut(large)), breaks(laidOut(narrow)));
    core.undo();
    core.undo();
    expect(onlyText(tester).rect, before.rect);
    expect(core.textEmbed(id: before.id)!.wrap, greaterThan(0));
  });

  testWidgets('a picked text box has a Float action, and the action bar keeps its size', (tester) async {
    await openCanvas(tester);
    await write(tester, 'Hello');
    await press(tester, const Offset(310, 200));
    expect(find.byTooltip('Float on screen'), findsOneWidget);
    final id = onlyText(tester).id;
    expect(pillButton(id, 'Rename ${core.listEmbeds().single.name}').hitTestable(), findsOneWidget);
    await openSettings(tester, id);
    for (final action in ['Clone', 'Cut', 'Copy', 'Delete']) {
      expect(find.text(action), findsOneWidget);
    }
    expect(find.byType(SelectionActionBar), findsNothing);
    expect(tester.getSize(faceOf(id)).height, 38);
  });

  testWidgets('screen readers get the words of the box', (tester) async {
    final handle = tester.ensureSemantics();
    await openCanvas(tester);
    await write(tester, '# Title\nsome **bold** words');
    await press(tester, outside);
    final words = find.semantics.byLabel('Title\nsome bold words');
    final before = words.evaluate().single.rect;
    core.pan(dx: 40, dy: 25);
    await frames(tester, 8);
    expect(words.evaluate().single.rect, rectMoreOrLessEquals(before.shift(const Offset(40, 25)), epsilon: 0.01));
    handle.dispose();
  });

  testWidgets('the caret stays above the keyboard on a phone', (tester) async {
    await openCanvas(tester, size: const Size(375, 760));
    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(find.byKey(const ValueKey('text-choice-box')));
    await frames(tester);
    await press(tester, const Offset(60, 600), kind: PointerDeviceKind.touch);
    expect(field, findsOneWidget);
    await type(tester, 'Hello');
    final map = find.byKey(const ValueKey('minimap-card'));
    expect(map, findsOne);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await frames(tester, 6);
    expect(tester.getRect(field).bottom, lessThan(460 - 56));
    expect(map, findsNothing);
    await type(tester, 'Hello\n' * 6);
    await frames(tester, 6);
    expect(tester.getRect(field).bottom, lessThan(460 - 56));
  });

  testWidgets('a new box takes a colour that reads well on the paper', (tester) async {
    for (final (paper, color) in [(0xFFFFFFFF, darkTextColor), (0xFF101418, lightTextColor)]) {
      paperOf(paper);
      await openCanvas(tester, blank: false);
      final box = await write(tester, 'Hello');
      expect(core.textEmbed(id: box.id)!.color, color.toARGB32());
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('saving and opening again gives the same text, place, size and breaks', (tester) async {
    await openCanvas(tester);
    final before = await write(tester, everything, at: const Offset(200, 90), to: const Offset(640, 120));
    core.zoomAt(x: 300, y: 300, factor: 0.73);
    final shown = onlyText(tester);
    final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
    final (words, lines) = (core.textEmbed(id: before.id)!, breaks(laidOut(before)));
    await tester.pumpWidget(const SizedBox());
    core.newCanvas();
    await tester.runAsync(() => core.openDocument(bytes: bytes));
    final after = onlyText(tester);
    expect(after.rect, shown.rect);
    expect((after.pageWidth, after.textStamp), (shown.pageWidth, shown.textStamp));
    expect(core.textEmbed(id: after.id), words);
    expect(breaks(laidOut(after)), lines);
  });

  test('no text loses a letter, however broken its marks are', () {
    final random = math.Random(168);
    const pieces = ['*', '**', '***', '==', '~~', '`', '```', r'$', r'$$', '#', '# ', '> ', '- ', '1. ', '- [ ] ', '- [x] ', '---',
      '\n', '\n', ' ', 'a', 'bc', 'مرحبا', '👩‍👩‍👧', '漢字', '\t', '|', '[x](y)', '\r', '\u0000'];
    for (var round = 0; round < 4000; round++) {
      final text = [for (var i = random.nextInt(14); i >= 0; i--) pieces[random.nextInt(pieces.length)]].join();
      final lines = textLines(text);
      expect([for (final line in lines) text.substring(line.start, line.end)].join('\n'), text);
      for (final line in lines) {
        final parts = textParts(text, line);
        expect(parts.map((part) => text.substring(part.start, part.end)).join(), text.substring(line.start, line.end), reason: text);
        for (final part in parts.where((part) => part.marks & greyMark != 0)) {
          if (line.kind == TextLineKind.fence) {
            expect((part.start, part.end), (line.start, line.end));
            expect(text.substring(part.start, part.end), matches(RegExp(r'^ {0,3}(?:`{3,}[^`]*|~{3,}.*)$')), reason: text);
            continue;
          }
          expect(text.substring(part.start, part.end), matches(RegExp(r'^([-*=~`#>\d.\[\] xX\t\r]*|```\w+\s*)$')), reason: text);
        }
      }
    }
  });

  testWidgets('a text of 20,000 letters is read and laid out in time that grows with its length', (tester) async {
    int cost(int letters) {
      final text = ('Some **words** and *more* == of ~~ them ` in ** a line\n' * (letters ~/ 55));
      return [for (var run = 0; run < 3; run++) () {
        final watch = Stopwatch()..start();
        for (final line in textLines(text)) {
          textParts(text, line);
        }
        return watch.elapsedMicroseconds;
      }()].reduce(math.min);
    }

    cost(20000);
    expect(cost(160000), lessThan(cost(20000) * 20 + 5000));
  });

  testWidgets('typed text and resting text look as designed', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 80));
    await keep(tester, 'typing-empty');
    await type(tester, everything);
    await keep(tester, 'typing');
    await key(tester, LogicalKeyboardKey.escape);
    await keep(tester, 'selected');
    await press(tester, outside);
    await keep(tester, 'resting');
    final image = await look(tester);
    final pixels = (await tester.runAsync(() => image.toByteData()))!;
    final yellow = highlightColor.toARGB32() & 0xFFFFFF;
    var found = 0;
    for (var i = 0; i < pixels.lengthInBytes; i += 4) {
      if (pixels.getUint32(i) >> 8 == yellow) found++;
    }
    expect(found, greaterThan(500));
    image.dispose();
  });
}
