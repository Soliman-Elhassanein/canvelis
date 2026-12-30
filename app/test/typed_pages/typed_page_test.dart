import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart' show RustEngine;
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/embeds/floating_layer.dart' show FloatingLayer, FloatingLayerState;
import 'package:canvelis/embeds/text_typing.dart' show MarkdownTyping, mostTypedLetters;
import 'package:canvelis/embeds/typed_page.dart';
import 'package:canvelis/screens/canvas_controls.dart' show SelectionActionBar, TextChoicePopover;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/memory_store.dart';
import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';

const _sampleNotes = '# Period\n\nTime one cycle from **peak** to peak.\n\n'
    'When a wave repeats, the period is T = 1/f. Measure ten cycles to cut down error.\n\n'
    '- first reading\n- second reading\n- third reading\n\n'
    '## Frequency\n\nFrequency counts cycles per second in hertz (Hz).\n\n'
    'Stop the clock after ten cycles and divide the count by elapsed time.\n\n'
    'Keep the graph neat so peaks stand out clearly from troughs.\n\n'
    'مرحبا بالعالم **غامق**';

Future<int> _addPage(
  WidgetTester tester, {
  String name = 'Wave notes',
  String text = _sampleNotes,
  Offset at = const Offset(16, 72),
  double width = 340,
  double? height,
  bool dark = false,
}) async {
  final tokens = dark ? BrandTokens.dark : BrandTokens.light;
  final paper = dark ? tokens.desk : Colors.white;
  final layout = TextBoxLayout(
    text,
    color: tokens.ink,
    size: typedPageSize,
    width: width,
    background: paper,
    padding: typedPagePadding,
    minHeight: typedPageMinHeight,
  );
  final pageHeight = height ?? layout.box.height;
  layout.dispose();
  final id = core.addTypedPage(
    name: name,
    text: text,
    images: const [],
    rect: [at.dx, at.dy, width, pageHeight],
  )!;
  coreChanged(tester);
  await frames(tester);
  return id;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('T opens Text choice menu immediately and pressing canvas closes it and places a text box', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    expect(find.byType(TextChoicePopover), findsOneWidget);
    expect(find.byKey(const ValueKey('text-choice-box')), findsOneWidget);
    for (final label in ['Page', 'Open .md', 'Continuous', 'A4', 'Letter', 'Save as .md']) {
      expect(find.text(label), findsNothing);
    }

    await press(tester, const Offset(320, 260));
    expect(find.byType(TextChoicePopover), findsNothing);
    expect(field, findsOneWidget);
    await type(tester, 'Label');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds().single.kind, core.EmbedKind.text);
    expect(core.textEmbed(id: core.listEmbeds().single.id)!.text, 'Label');
  });

  testWidgets('dock Text button opens and toggles choice menu and Page Continuous creates a continuous page', (tester) async {
    await openCanvas(tester);
    await tester.tap(find.byTooltip('Text'));
    await frames(tester);
    expect(find.byType(TextChoicePopover), findsOneWidget);

    await tester.tap(find.byTooltip('Text'));
    await frames(tester);
    expect(find.byType(TextChoicePopover), findsNothing);

    await openPageMenu(tester);
    await tester.tap(find.byKey(const ValueKey('text-choice-continuous')));
    await frames(tester);
    expect(find.byType(TextChoicePopover), findsNothing);

    await press(tester, const Offset(240, 180));
    expect(field, findsOneWidget);
    await type(tester, '# Heading\n\nBody');
    await key(tester, LogicalKeyboardKey.escape);
    final item = core.listEmbeds().single;
    expect(item.kind, core.EmbedKind.page);
    final page = core.typedPage(id: item.id)!;
    expect(page.text, '# Heading\n\nBody');
    expect(page.paperWidthMm, isNull);
    expect(page.paperHeightMm, isNull);
  });

  testWidgets('compact dock at 375px opens Text choice menu and selects Continuous page', (tester) async {
    await openCanvas(tester, size: const Size(375, 812), settings: const DeviceSettings(compact: true));
    await tester.tap(find.byTooltip(RegExp('^Tools,')));
    await frames(tester);
    await tester.tap(find.byTooltip('Text'));
    await frames(tester);
    expect(find.byType(TextChoicePopover), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    await openPageMenu(tester);
    expect(find.byKey(const ValueKey('text-choice-continuous')), findsOneWidget);
    await keep(tester, 'step2-compact-menu-375');
    await tester.tap(find.byKey(const ValueKey('text-choice-continuous')));
    await frames(tester);
    await press(tester, const Offset(40, 140));
    expect(field, findsOneWidget);
    await type(tester, 'Phone page');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds().single.kind, core.EmbedKind.page);
    expect(core.typedPage(id: core.listEmbeds().single.id)!.text, 'Phone page');
  });

  testWidgets('continuous page continues lists, handles RTL, keeps empty page on Escape and tap outside, and places caret across marks', (tester) async {
    await openCanvas(tester);
    await openPageMenu(tester);
    await tester.tap(find.byKey(const ValueKey('text-choice-continuous')));
    await frames(tester);
    await press(tester, const Offset(200, 140));
    expect(field, findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds(), hasLength(1));
    expect(core.listEmbeds().single.kind, core.EmbedKind.page);
    final emptyId = core.listEmbeds().single.id;
    expect(core.typedPage(id: emptyId)!.text, '');

    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(240, 180));
    expect(field, findsOneWidget);
    await type(tester, '- alpha');
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '- alpha\n',
      selection: TextSelection.collapsed(offset: 8),
    ));
    await frames(tester);
    expect(tester.widget<TextField>(field).controller!.text, '- alpha\n- ');
    await press(tester, const Offset(1050, 680));
    expect(field, findsNothing);
    expect(core.typedPage(id: emptyId)!.text, '- alpha\n- ');

    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(240, 180));
    const rtl = 'مرحبا بالعالم **غامق**';
    await type(tester, rtl);
    expect(tester.widget<TextField>(field).textDirection, TextDirection.rtl);
    await key(tester, LogicalKeyboardKey.escape);

    const words = '# Title\n\nOne **bold** word\n\n- first\n- second\n\nLast line';
    final pageId = await _addPage(tester, text: words, at: const Offset(200, 120), width: 420);
    await key(tester, LogicalKeyboardKey.keyS);
    final frame = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero)
        .pinnedEmbeds.firstWhere((embed) => embed.id == pageId);
    final layout = TextBoxLayout.fromPage(core.typedPage(id: pageId)!, frame.pageWidth,
        ink: BrandTokens.light.ink, paper: Colors.white);
    for (final (part, into) in [('Title', 2), ('bold', 2), ('second', 4), ('Last line', 9)]) {
      final block = layout.blocks.firstWhere((block) => block.text.contains(part));
      final at = block.at + block.painter.getOffsetForCaret(TextPosition(offset: block.text.indexOf(part) + into), Rect.zero) +
          Offset(0, block.painter.height / 2);
      await press(tester, Offset(frame.rect[0], frame.rect[1]) + at, times: 2);
      expect(tester.widget<TextField>(field).controller!.selection, TextSelection.collapsed(offset: words.indexOf(part) + into), reason: part);
      await key(tester, LogicalKeyboardKey.escape);
    }
    layout.dispose();
  });

  for (final page in [true, false]) {
    for (final (link, definition, action, expected, start, end) in [
      ('[x][]', '[x]: /url', 'Bold', '[**x**][x]', 1, 2),
      ('[x]', '[x]: /url', 'Bold', '[**x**][x]', 1, 2),
      ('[x]', '> [x]: /url', 'Bold', '[**x**][x]', 2, 1),
      ('**[x]**', '[x]: /url', 'Clear formatting', '[x]', 4, 3),
      ('**[x] y**', '[x]: /url', 'Clear formatting', '[**x**][x] y', 6, 7),
    ]) {
      testWidgets('$action keeps $link linked to $definition through history and reopening on page=$page', (tester) async {
        await openCanvas(tester);
        final source = '$link\n\n$definition';
        final result = '$expected\n\n$definition';
        const at = Offset(200, 180);
        if (page) {
          await _addPage(tester, text: source, at: at, width: 420);
        } else {
          addText(source, at: at);
          coreChanged(tester);
          await frames(tester);
        }
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, at + const Offset(42, 25));
        final field = tester.state<EditableTextState>(find.byType(EditableText));
        final editor = field.widget.controller;
        await tester.pump(const Duration(seconds: 1));
        field.userUpdateTextEditingValue(editor.value.copyWith(
          selection: TextSelection(baseOffset: start, extentOffset: end),
        ), SelectionChangedCause.drag);
        await frames(tester);
        await tester.tap(find.byTooltip(action));
        await frames(tester, 12);
        expect(editor.text, result);
        field.widget.undoController!.undo();
        await frames(tester);
        expect(editor.text, source);
        field.widget.undoController!.redo();
        await frames(tester);
        expect(editor.text, result);
        await key(tester, LogicalKeyboardKey.escape);
        final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 3))))!;
        core.newCanvas();
        await tester.runAsync(() => core.openDocument(bytes: bytes));
        final id = core.listEmbeds().single.id;
        expect(page ? core.typedPage(id: id)!.text : core.textEmbed(id: id)!.text, result);
      });
    }

    for (final (kind, reference) in [
      ('inline destination', '[x][id]\n\n[id]: https://host/a*b*c'),
      ('label', '[x][a*b*c]\n\n[a*b*c]: https://host/path'),
      ('continued destination', '[x][id]\n\n[id]:\n  https://host/a*b*c'),
    ]) {
      testWidgets('clearing around a reference preserves its destination through history and reopen, page=$page $kind', (tester) async {
        await openCanvas(tester);
        final before = '**visible**\n$reference';
        final after = 'visible\n$reference';
        const at = Offset(200, 180);
        if (page) {
          await _addPage(tester, text: before, at: at, width: 420);
        } else {
          addText(before, at: at);
          coreChanged(tester);
          await frames(tester);
        }
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, at + const Offset(42, 25));
        final state = tester.state<EditableTextState>(find.byType(EditableText));
        final editor = state.widget.controller;
        await tester.pump(const Duration(seconds: 1));
        state.userUpdateTextEditingValue(editor.value.copyWith(
          selection: TextSelection(baseOffset: 0, extentOffset: before.length),
        ), SelectionChangedCause.drag);
        await frames(tester);
        await tester.tap(find.byTooltip('Clear formatting'));
        await frames(tester, 12);
        expect(editor.text, after);
        state.widget.undoController!.undo();
        await frames(tester);
        expect(editor.text, before);
        state.widget.undoController!.redo();
        await frames(tester);
        expect(editor.text, after);
        await key(tester, LogicalKeyboardKey.escape);
        final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 3))))!;
        core.newCanvas();
        await tester.runAsync(() => core.openDocument(bytes: bytes));
        final id = core.listEmbeds().single.id;
        expect(page ? core.typedPage(id: id)!.text : core.textEmbed(id: id)!.text, after);
      });
    }

    for (final (action, before, start, end, insert, after) in [
      ('formatted multiline paste', '**abc**', 2, 5, 'X\n📝', '**X**\n**📝**'),
      ('Enter before space', '**one two**', 5, 5, '\n', '**one**\n **two**'),
      ('Enter after underline', '**a<u>b</u>c**', 7, 7, '\n', '**a<u>b</u>**\n**c**'),
    ]) {
      testWidgets('$action survives undo, autosave and reopening on page=$page', (tester) async {
        final store = MemoryStore();
        await openCanvas(tester, autosave: Autosave(store));
        const suffix = '\n[x](https://host/a*b*c)\n~~~md\n**literal**\n~~~';
        final source = '$before$suffix';
        final expected = '$after$suffix';
        const at = Offset(200, 180);
        if (page) {
          await _addPage(tester, text: source, at: at, width: 420);
        } else {
          addText(source, at: at);
          coreChanged(tester);
          await frames(tester);
        }
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, at + const Offset(42, 25));
        final editor = tester.state<EditableTextState>(find.byType(EditableText));
        final controller = editor.widget.controller;
        await tester.pump(const Duration(seconds: 1));
        final savedBefore = store.saved;
        controller.selection = TextSelection(baseOffset: start, extentOffset: end);
        editor.userUpdateTextEditingValue(TextEditingValue(
          text: source.replaceRange(start, end, insert), selection: TextSelection.collapsed(offset: start + insert.length),
        ), SelectionChangedCause.toolbar);
        await frames(tester, 12);
        expect(controller.text, expected);
        await key(tester, LogicalKeyboardKey.keyZ, control: true);
        expect(controller.text, source);
        await tester.tap(find.byTooltip('Redo'));
        await frames(tester);
        expect(controller.text, expected);
        await tester.pump(Autosave.delay);
        expect(store.saved, greaterThan(savedBefore));
        final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
        await key(tester, LogicalKeyboardKey.escape);
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await tester.runAsync(() => core.openDocument(bytes: bytes));
        final id = core.listEmbeds().single.id;
        expect(page ? core.typedPage(id: id)!.text : core.textEmbed(id: id)!.text, expected);
      });
    }
  }

  testWidgets('Show Markdown stays local to a box or page through edits and reopening', (tester) async {
    await openCanvas(tester);
    const boxSource = '**bold** and <u>underlined</u>';
    const pageSource = '## Heading\n<mark style="background-color: #abcdef">word</mark>';
    final box = addText(boxSource, at: const Offset(170, 350), width: 360);
    final page = await _addPage(tester, text: pageSource, at: const Offset(660, 220), width: 360);
    await pillAction(tester, box, 'Show Markdown');
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(195, 364));
    MarkdownTyping current() => tester.widget<TextField>(field).controller! as MarkdownTyping;
    expect(current().showMarkdown, isTrue);
    await type(tester, '$boxSource!');
    final editor = current();
    editor.selection = const TextSelection(baseOffset: 2, extentOffset: 6);
    final before = editor.value;
    await frames(tester);
    expect(find.byTooltip('Font color'), findsOneWidget);
    await openPill(tester, box);
    expect(pillButton(box, 'Show Markdown').hitTestable(), findsOneWidget);
    await pillAction(tester, box, 'Show Markdown');
    expect(current(), same(editor));
    expect(current().showMarkdown, isFalse);
    expect(current().value, before);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    await key(tester, LogicalKeyboardKey.escape);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(720, 250));
    expect(current().showMarkdown, isFalse);
    await pillAction(tester, page, 'Show Markdown');
    expect(current().showMarkdown, isTrue);
    expect(current().text, pageSource);
    await key(tester, LogicalKeyboardKey.escape);
    final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.runAsync(() => core.openDocument(bytes: bytes));
    expect(core.textEmbed(id: box)!.text, '$boxSource!');
    expect(core.typedPage(id: page)!.text, pageSource);
  });

  testWidgets('IME composing survives autosave and format 20 round-trips while non-page canvas stays below 19', (tester) async {
    final store = MemoryStore();
    await openCanvas(tester, autosave: Autosave(store));
    addText('Plain box', at: const Offset(100, 100));
    final plainSaved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
    expect(plainSaved[4], lessThan(19));

    final id = await _addPage(tester, text: '', at: const Offset(200, 140), width: 400);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(240, 180));
    const composing = TextEditingValue(
      text: 'Wave wor',
      selection: TextSelection.collapsed(offset: 8),
      composing: TextRange(start: 5, end: 8),
    );
    tester.testTextInput.updateEditingValue(composing);
    await frames(tester);
    final state = tester.state<EditableTextState>(find.byType(EditableText));
    tester.testTextInput.log.clear();
    await tester.pump(Autosave.delay);
    expect(store.saved, 1);
    final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 2))))!;
    expect(saved[4], 20);
    expect(tester.widget<TextField>(field).controller!.value, composing);
    expect(tester.state<EditableTextState>(find.byType(EditableText)), same(state));
    expect(tester.testTextInput.log.map((call) => call.method), isNot(contains('TextInput.setEditingState')));
    expect(core.typedPage(id: id)!.text, '');

    await key(tester, LogicalKeyboardKey.escape);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.runAsync(() => core.openDocument(bytes: saved));
    coreChanged(tester);
    await frames(tester);
    final reopened = core.listEmbeds().firstWhere((embed) => embed.kind == core.EmbedKind.page);
    expect(core.typedPage(id: reopened.id)!.text, 'Wave wor');
  });

  testWidgets('limits enforce mostTypedLetters and MAX_EMBEDS on add and convert', (tester) async {
    await openCanvas(tester);
    await _addPage(tester, text: '', at: const Offset(200, 140), width: 400);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(240, 180));
    final over = 'a' * (mostTypedLetters + 1);
    await type(tester, over);
    expect(tester.widget<TextField>(field).controller!.text.length, 0);
    expect(find.text('This page is full. Go on in a new one.'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);

    core.newCanvas();
    for (var i = 0; i < 200; i++) {
      expect(core.addTypedPage(name: '', text: '', images: const [], rect: [20, 20, 220, 200]), isNotNull);
    }
    expect(core.addTypedPage(name: '', text: '', images: const [], rect: [20, 20, 220, 200]), isNull);
    expect(core.startText(x: 40, y: 40), isTrue);
    final extraText = core.addStyledText(text: 'x', color: 0xFF000000, size: 20, wrap: 0, width: 80, height: 40)!;
    expect(core.convertTextToPage(id: extraText, width: 340, height: 200), isNull);
  });

  for (final floating in [false, true]) {
    testWidgets('pen toggles wide page and its pill once, floating $floating', (tester) async {
      await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
      final id = await _addPage(tester, text: _sampleNotes, at: const Offset(220, 220), width: 360);
      if (floating) await pillAction(tester, id, 'Float on screen');
      await openPill(tester, id);
      Future<void> pen(Finder target) async {
        await tester.tapAt(tester.getCenter(target), kind: PointerDeviceKind.stylus);
        await settlePill(tester);
      }
      final view = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).viewRevision;
      await pen(pillButton(id, 'Open wide'));
      if (gripOf(id).evaluate().isNotEmpty) await pen(gripOf(id));
      expect(gripOf(id), findsNothing);
      await pen(pillOf(id));
      await pen(pillButton(id, 'Restore size'));
      expect(tester.widget<FloatingLayer>(find.byType(FloatingLayer).first).wideId, isNull);
      expect(core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).viewRevision, view);
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
    });

    testWidgets('wide page keeps More actions, floating $floating', (tester) async {
      await openCanvas(tester, size: const Size(1280, 800), settings: const DeviceSettings(penPopupShown: true));
      final id = await _addPage(tester, text: _sampleNotes, at: const Offset(220, 220), width: 360);
      if (floating) await pillAction(tester, id, 'Float on screen');
      await pillAction(tester, id, 'Open wide');
      await openSettings(tester, id);
      expect(find.text('Save as .md'), findsOneWidget);
      expect(find.text('Copy'), findsOneWidget);
      await tester.tap(find.text('Cut'));
      await settlePill(tester);
      expect(core.listEmbeds(), isEmpty);
    });
  }

  testWidgets('page bar stays 38px, floating page scrolls internally, and wide mode preserves width and draws beside it', (tester) async {
    await openCanvas(tester, size: const Size(1280, 800), settings: const DeviceSettings(penPopupShown: true));
    final id = await _addPage(tester, text: '$_sampleNotes\n\n$_sampleNotes', at: const Offset(120, 120), width: 360);
    await openPill(tester, id);
    expect(tester.getRect(faceOf(id)).height, closeTo(38, 0.01));

    await openSettings(tester, core.listEmbeds().single.id);
    await frames(tester);
    expect(find.text('Rename'), findsNothing);
    expect(pillButton(id, 'Float on screen'), findsOneWidget);
    expect(find.text('Layer'), findsOneWidget);
    expect(find.text('Save as .md'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    await pillAction(tester, id, 'Float on screen');
    await frames(tester);

    final windowFinder = find.byKey(ValueKey('typed-page-window-$id'));
    expect(windowFinder, findsOneWidget);
    await openPill(tester, id);
    final barHeight = tester.getRect(faceOf(id)).height;
    expect(barHeight, closeTo(38, 0.01));

    final scroll = find.byKey(ValueKey('page-scroll-$id'));
    final scrollable = tester.widget<SingleChildScrollView>(scroll).controller!;
    final windowState = tester.state<TypedPageWindowState>(windowFinder);
    final buildsBeforeScroll = windowState.debugLayoutBuilds;
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    for (final offset in [60.0, 120.0, 40.0, 100.0, 0.0]) {
      scrollable.jumpTo(offset);
      await frames(tester);
    }
    expect(windowState.debugLayoutBuilds, buildsBeforeScroll);

    core.moveFloatingEmbed(id: id, rect: [240, 100, 360, 400], commit: true);
    coreChanged(tester);
    await frames(tester);
    final beforeScaleRect = tester.getRect(windowFinder);
    final beforeScalePageWidth = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero)
        .floatingEmbeds.single.pageWidth;
    final scaleCorner = tester.getCenter(find.byKey(const ValueKey('floating-scale')));
    await press(tester, scaleCorner, to: scaleCorner + const Offset(-60, 40));
    final afterScaleEmbed = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero)
        .floatingEmbeds.single;
    final afterScaleRect = tester.getRect(windowFinder);
    expect(afterScaleEmbed.pageWidth, closeTo(beforeScalePageWidth, 0.5));
    expect(afterScaleRect.width, greaterThan(beforeScaleRect.width + 20));
    expect(tester.getRect(faceOf(id)).height, closeTo(38, 1.0));

    final layerState = tester.state<FloatingLayerState>(find.byType(FloatingLayer));
    final beforeStepWidth = afterScaleEmbed.pageWidth;
    layerState.step(id, resize: 40);
    await frames(tester);
    final afterStepEmbed = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero)
        .floatingEmbeds.single;
    expect(afterStepEmbed.pageWidth, closeTo(beforeStepWidth, 0.5));

    final beforeRect = tester.getRect(windowFinder);
    final beforeResizePageWidth = afterStepEmbed.pageWidth;
    final resizeCorner = tester.getCenter(find.byKey(const ValueKey('floating-resize')));
    await press(tester, resizeCorner, to: resizeCorner + const Offset(80, 60));
    final afterResizeEmbed = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero)
        .floatingEmbeds.single;
    final afterResizeRect = tester.getRect(windowFinder);
    expect(afterResizeEmbed.pageWidth, greaterThan(beforeResizePageWidth + 20));
    expect(afterResizeRect.width, greaterThan(beforeRect.width + 40));
    expect(tester.getRect(faceOf(id)).height, closeTo(38, 1.0));

    final beforeWideWidth = afterResizeEmbed.pageWidth;
    await pillAction(tester, core.listEmbeds().single.id, 'Open wide');
    await frames(tester);
    expect(tester.getRect(faceOf(id)).height, closeTo(38, 0.01));
    final wideRect = tester.getRect(windowFinder);
    expect(wideRect.width, inInclusiveRange(800, 960));
    expect(1280 - wideRect.right, greaterThan(200));

    await tester.tapAt(wideRect.center);
    await frames(tester);
    expect(field, findsOneWidget);
    await type(tester, '$_sampleNotes\nExtra line in wide');
    await key(tester, LogicalKeyboardKey.escape);

    await pillAction(tester, id, 'Restore size');
    await frames(tester);
    expect(core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).floatingEmbeds.single.pageWidth,
        closeTo(beforeWideWidth, 0.5));
    expect(core.typedPage(id: id)!.text, endsWith('Extra line in wide'));

    await openSettings(tester, core.listEmbeds().single.id);
    await frames(tester);
    expect(pillButton(id, 'Pin to canvas'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    await pillAction(tester, id, 'Pin to canvas');
    await frames(tester);
    expect(core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).pinnedEmbeds.single.id, id);

    final pinnedWidth = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).pinnedEmbeds.single.pageWidth;
    await pillAction(tester, core.listEmbeds().single.id, 'Open wide');
    await frames(tester);
    final wideWindowState = tester.state<TypedPageWindowState>(windowFinder);
    final wideBuildsBefore = wideWindowState.debugLayoutBuilds;
    final wideScroll = tester.widget<SingleChildScrollView>(scroll).controller!;
    if (wideScroll.position.maxScrollExtent > 0) {
      for (final offset in [40.0, 80.0, 0.0]) {
        wideScroll.jumpTo(offset.clamp(0.0, wideScroll.position.maxScrollExtent));
        await frames(tester);
      }
    }
    expect(wideWindowState.debugLayoutBuilds, wideBuildsBefore);
    await tester.tapAt(tester.getCenter(windowFinder));
    await frames(tester);
    await type(tester, '$_sampleNotes\nWide pinned edit');
    await pillAction(tester, id, 'Restore size');
    await frames(tester);
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).pinnedEmbeds.single.pageWidth,
        closeTo(pinnedWidth, 0.5));
    expect(core.typedPage(id: id)!.text, endsWith('Wide pinned edit'));
  });

  testWidgets('stylus press on empty canvas with Text tool ends typing without placing a second box or page', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(200, 180));
    expect(field, findsOneWidget);
    await type(tester, 'First box');
    await press(tester, const Offset(900, 300), kind: PointerDeviceKind.stylus);
    expect(field, findsNothing);
    expect(core.listEmbeds(), hasLength(1));
    expect(core.textEmbed(id: core.listEmbeds().single.id)!.text, 'First box');

    core.newCanvas();
    coreChanged(tester);
    await frames(tester);
    await openPageMenu(tester);
    await tester.tap(find.byKey(const ValueKey('text-choice-continuous')));
    await frames(tester);
    await press(tester, const Offset(200, 140));
    expect(field, findsOneWidget);
    await type(tester, 'First page');
    await press(tester, const Offset(900, 300), kind: PointerDeviceKind.stylus);
    expect(field, findsNothing);
    expect(core.listEmbeds(), hasLength(1));
    expect(core.typedPage(id: core.listEmbeds().single.id)!.text, 'First page');
  });

  testWidgets('stylus press outside while typing finishes page without losing text and draws immediately', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    final id = await _addPage(tester, text: 'Notes', at: const Offset(180, 140), width: 360);
    await key(tester, LogicalKeyboardKey.keyP);
    await press(tester, const Offset(240, 180), times: 2);
    expect(field, findsOneWidget);
    await type(tester, 'Notes kept');
    final before = core.debugSessionStats().strokeCount.toInt();
    await press(tester, const Offset(900, 300), to: const Offset(1020, 420), kind: PointerDeviceKind.stylus);
    expect(field, findsNothing);
    expect(core.typedPage(id: id)!.text, 'Notes kept');
    expect(core.debugSessionStats().strokeCount.toInt(), before + 1);
  });

  testWidgets('text settings offer Convert to page without a second selection bar, preserves position and undoes once', (tester) async {
    await openCanvas(tester);
    expect(SelectionActionBar.sizeFor(image: true, floats: true), const Size(7 * 48 + 18 + 8, 56));
    final id = addText('Convert me', at: const Offset(260, 220), width: 240);
    core.setTool(tool: core.Tool.select);
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await frames(tester);
    final beforeRect = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).pinnedEmbeds.single.pictureRect;
    expect(find.byType(SelectionActionBar), findsNothing);

    await openSettings(tester, id);
    await frames(tester);
    expect(find.text('Convert to page'), findsOneWidget);
    expect(find.text('Rename'), findsNothing);
    expect(find.text('Layer'), findsOneWidget);
    await tester.tap(find.text('Convert to page'));
    await frames(tester);

    final afterEmbed = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).pinnedEmbeds.single;
    expect(afterEmbed.kind, core.EmbedKind.page);
    expect(afterEmbed.pictureRect.topLeft, beforeRect.topLeft);
    expect(core.typedPage(id: id)!.text, 'Convert me');

    core.undo();
    coreChanged(tester);
    await frames(tester);
    expect(core.listEmbeds().single.kind, core.EmbedKind.text);
    expect(core.textEmbed(id: id)!.text, 'Convert me');

    core.floatEmbed(id: id);
    coreChanged(tester);
    await frames(tester);
    await openSettings(tester, id);
    await frames(tester);
    await tester.tap(find.text('Convert to page'));
    await frames(tester);
    expect(core.listEmbeds().single.kind, core.EmbedKind.page);
    expect(core.typedPage(id: id)!.text, 'Convert me');
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('screenshots at ${width.toInt()}px', (tester) async {
      final size = Size(width, 800);
      await openCanvas(tester, size: size, settings: const DeviceSettings(penPopupShown: true));
      await openPageMenu(tester);
      await keep(tester, 'step2-menu-${width.toInt()}');
      await key(tester, LogicalKeyboardKey.escape);

      await openCanvas(tester, size: size, settings: const DeviceSettings(penPopupShown: true));
      final pageWidth = width < 500 ? 343.0 : 380.0;
      final floatId = await _addPage(tester, at: const Offset(16, 80), width: pageWidth);
      core.floatEmbed(id: floatId);
      coreChanged(tester);
      await frames(tester);
      final scroll = tester.widget<SingleChildScrollView>(find.byKey(ValueKey('page-scroll-$floatId'))).controller!;
      if (scroll.hasClients && scroll.position.maxScrollExtent > 0) {
        scroll.jumpTo(40);
        await frames(tester);
      }
      await keep(tester, 'step2-floating-${width.toInt()}');

      await openCanvas(tester, size: size, dark: true, settings: const DeviceSettings(penPopupShown: true));
      await _addPage(tester, at: Offset(width < 500 ? 16 : 80, 120), width: width < 500 ? 296.0 : 520.0, dark: true);
      await openSettings(tester, core.listEmbeds().single.id);
      await frames(tester);
      await keep(tester, 'step2-dark-menu-${width.toInt()}');

      await openCanvas(tester, size: size, settings: const DeviceSettings(penPopupShown: true));
      await _addPage(tester, at: Offset(width < 500 ? 16 : 40, 100), width: width < 500 ? 343.0 : 480.0);
      await pillAction(tester, core.listEmbeds().single.id, 'Open wide');
      await frames(tester);
      expect(find.text('Wave notes'), findsOneWidget);
      final rightStrip = width < 500 ? width - 24 : width - 140;
      await key(tester, LogicalKeyboardKey.keyP);
      await press(tester, Offset(rightStrip, 240), to: Offset(rightStrip - 18, 360), kind: PointerDeviceKind.stylus);
      await keep(tester, 'step2-wide-${width.toInt()}');
      expect(core.debugSessionStats().strokeCount.toInt(), greaterThan(0));
    });
  }

  testWidgets('unchanged pinned and floating pages do not re-read typedPage or typedPageImages across frames', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    final png = (await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 64, 48), Paint()..color = BrandTokens.light.ink);
      final image = await recorder.endRecording().toImage(64, 48);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return data!.buffer.asUint8List();
    }))!;
    final budget = core.pageImageBudget();
    final intake = (await tester.runAsync(() => core.intakeBytes(bytes: png, budgetLeft: budget)))!;
    final assetId = core.registerPageImages(items: [intake.item!]).single;
    core.addTypedPage(
      name: 'Pinned',
      text: 'Pinned words\n\n![p](asset:$assetId)',
      images: [assetId],
      rect: [40, 120, 320, 260],
    );
    final floatingId = core.addTypedPage(
      name: 'Floating',
      text: 'Floating words\n\n![f](asset:$assetId)',
      images: [assetId],
      rect: [440, 120, 360, 300],
    )!;
    core.floatEmbed(id: floatingId);
    coreChanged(tester);
    await frames(tester);

    final readsBefore = RustEngine.debugTypedPageReads;
    final imageReadsBefore = RustEngine.debugTypedPageImageReads;
    for (var i = 0; i < 8; i++) {
      core.pan(dx: 8, dy: 4);
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(RustEngine.debugTypedPageReads - readsBefore, 0);
    expect(RustEngine.debugTypedPageImageReads - imageReadsBefore, 0);

    core.changeTypedPage(
      id: floatingId,
      text: 'Floating words edited\n\n![f](asset:$assetId)',
      images: [assetId],
      width: 360,
      height: 300,
    );
    coreChanged(tester);
    await frames(tester);
    final readsAfterEdit = RustEngine.debugTypedPageReads;
    final imageReadsAfterEdit = RustEngine.debugTypedPageImageReads;
    expect(readsAfterEdit, greaterThan(readsBefore));
    for (var i = 0; i < 5; i++) {
      core.pan(dx: -6, dy: -3);
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(RustEngine.debugTypedPageReads - readsAfterEdit, 0);
    expect(RustEngine.debugTypedPageImageReads - imageReadsAfterEdit, 0);
  });
}
