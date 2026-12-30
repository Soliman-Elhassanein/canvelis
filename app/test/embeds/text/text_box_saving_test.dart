import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/screens/compact_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind, kPrimaryButton, kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/memory_store.dart';
import '../../support/pills.dart';
import '../../support/text_boxes.dart';
import '../../support/web_pages.dart' show webPicturePng;

const _box = Offset(400, 217);
const _outside = Offset(1000, 650);

Future<String> _saved(WidgetTester tester) async => (await tester.runAsync(() async {
  final file = await core.saveDocument(canvasId: List.filled(16, 1));
  return [for (final embed in (await core.previewStrokes(bytes: file, maxPoints: 10)).embeds) ?embed.text?.text].join('|');
}))!;

String get _shown => [
  for (final embed in core.listEmbeds())
    if (embed.kind == core.EmbedKind.text) core.textEmbed(id: embed.id)!.text,
].join('|');

TextField _typing(WidgetTester tester) => tester.widget<TextField>(field);

Future<void> _open(WidgetTester tester, String text) async {
  addText(text, at: const Offset(200, 200));
  await key(tester, LogicalKeyboardKey.keyS);
  await press(tester, _box, times: 2);
  expect(_typing(tester).controller!.text, text);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  for (final (label, expected) in [
    ('Font color', '<span style="color: #123456">River</span> stream'),
    ('Highlight color', '<mark style="background-color: #123456">River</mark> stream'),
  ]) {
    testWidgets('phone selection overflow keeps $label available', (tester) async {
      await openCanvas(tester, size: const Size(375, 800));
      final id = addText('River stream', at: const Offset(87, 350), width: 200);
      await key(tester, LogicalKeyboardKey.keyS);
      await press(tester, const Offset(127, 366), times: 2);
      final state = tester.state<EditableTextState>(find.byType(EditableText));
      final editor = state.widget.controller;
      state.userUpdateTextEditingValue(editor.value.copyWith(
        selection: const TextSelection(baseOffset: 0, extentOffset: 5),
      ), SelectionChangedCause.drag);
      await frames(tester);
      await tester.tap(find.descendant(of: find.byType(TextSelectionToolbar), matching: find.byIcon(Icons.more_vert)));
      await frames(tester);
      expect(editor.selection, const TextSelection(baseOffset: 0, extentOffset: 5));
      expect(state.widget.focusNode.hasFocus, isTrue);
      expect(find.byTooltip(label).hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip(label));
      await frames(tester);
      await tester.enterText(find.byKey(const ValueKey('color-picker-hex')), '#123456');
      await tester.pump();
      await tester.tap(find.text('Use'));
      await frames(tester);
      expect(state.widget.focusNode.hasFocus, isTrue);
      expect(editor.text, expected);
      await key(tester, LogicalKeyboardKey.escape);
      expect(core.textEmbed(id: id)!.text, expected);
    });
  }

  for (final width in [375.0, 820.0, 1280.0]) {
    for (final (delay, clear) in [(16, false), (80, false), (16, true), (80, true)]) {
      testWidgets('expanded Text at $width retains selection during a ${delay}ms touch, clear=$clear', (tester) async {
        await openCanvas(tester, size: Size(width, 800), settings: const DeviceSettings(compact: false));
        final id = addText('River stream', at: Offset(width / 2 - 100, 350), width: 200);
        final before = clear ? DrawingPresets.yellow : null;
        final after = clear ? null : DrawingPresets.yellow;
        if (clear) expect(core.setTextBackground(id: id, background: before), isTrue);
        final select = find.byTooltip('Select');
        if (select.hitTestable().evaluate().isEmpty) {
          final strip = find.ancestor(of: select, matching: find.byType(SingleChildScrollView)).first;
          await tester.timedDragFrom(tester.getCenter(strip) + const Offset(65, 0),
              const Offset(-130, 0), const Duration(milliseconds: 500));
          await frames(tester, 8);
        }
        final duration = Duration(milliseconds: delay);
        Future<void> touch(Finder target, {bool selected = false, bool cancel = false}) async {
          final gesture = await tester.startGesture(tester.getCenter(target.hitTestable()), kind: PointerDeviceKind.touch);
          await tester.pump(duration);
          if (selected) expect(onlyText(tester).selected, isTrue);
          if (cancel) {
            await gesture.cancel(timeStamp: duration);
          } else {
            await gesture.up(timeStamp: duration);
          }
          await frames(tester);
        }
        await touch(select);
        final box = Offset(width / 2 - 60, 366);
        await press(tester, box, kind: PointerDeviceKind.touch);
        expect(field, findsNothing);
        final text = find.byTooltip('Text');
        await touch(text, selected: true, cancel: true);
        expect(onlyText(tester).selected, isTrue);
        expect(find.byTooltip('Background: Yellow'), findsNothing);
        await press(tester, Offset(width / 2, 540), kind: PointerDeviceKind.touch);
        expect(onlyText(tester).selected, isFalse);
        await press(tester, box, kind: PointerDeviceKind.touch);
        await touch(text, selected: true);
        await touch(find.byTooltip(clear ? 'Background: None' : 'Background: Yellow'));
        expect(core.textEmbed(id: id)!.background, after);
        await touch(find.byTooltip('Undo'));
        expect(core.textEmbed(id: id)!.background, before);
        await touch(find.byTooltip('Redo'));
        expect(core.textEmbed(id: id)!.background, after);
      });
    }
  }

  for (final (active, clear, outside) in [
    (false, false, false), (false, true, false), (true, false, false), (true, true, false), (false, false, true),
  ]) {
    testWidgets('scrolling the expanded dock keeps the Text target, editing=$active clear=$clear outside=$outside', (tester) async {
      await openCanvas(tester, size: const Size(375, 800), settings: const DeviceSettings(compact: false));
      const original = 'River stream';
      final id = addText(original, at: const Offset(87.5, 350), width: 200);
      final before = clear ? DrawingPresets.yellow : null;
      final after = clear ? null : DrawingPresets.yellow;
      if (clear) expect(core.setTextBackground(id: id, background: before), isTrue);
      final text = find.byTooltip('Text');
      final strip = find.ancestor(of: text, matching: find.byType(SingleChildScrollView)).first;
      Future<void> tap(String label) async {
        await tester.tap(find.byTooltip(label).hitTestable(), kind: PointerDeviceKind.touch);
        await frames(tester);
      }
      Future<void> swipe(double dx) async {
        final center = tester.getCenter(strip);
        await tester.timedDragFrom(center - Offset(dx / 2, 0), Offset(dx, 0), const Duration(milliseconds: 500));
        await frames(tester, 8);
      }
      if (find.byTooltip('Select').hitTestable().evaluate().isEmpty) await swipe(-130);
      await tap('Select');
      await swipe(105);
      await press(tester, const Offset(127.5, 366), kind: PointerDeviceKind.touch, times: active ? 2 : 1);
      if (active) {
        await type(tester, 'River bank');
      } else {
        expect(onlyText(tester).selected, isTrue);
        expect(field, findsNothing);
      }
      expect(text.hitTestable(), findsNothing);
      await swipe(-130);
      if (active) {
        expect(_typing(tester).controller!.text, 'River bank');
      } else {
        expect(onlyText(tester).selected, isTrue);
        if (outside) {
          await press(tester, const Offset(280, 540), kind: PointerDeviceKind.touch);
          expect(onlyText(tester).selected, isFalse);
        }
      }
      await tap('Text');
      await tap(clear ? 'Background: None' : 'Background: Yellow');
      final words = active ? 'River bank' : original;
      void verify(String expected, int? background) {
        final box = core.textEmbed(id: id)!;
        expect((box.text, box.background), (expected, background));
      }
      if (outside) {
        verify(original, before);
        return;
      }
      verify(words, after);
      await tap('Undo');
      verify(words, before);
      if (active) {
        await tap('Undo');
        verify(original, before);
        await tap('Redo');
        verify(words, before);
      }
      await tap('Redo');
      verify(words, after);
    });
  }

  for (final route in ['secondary', 'secondary Space', 'cancel mouse', 'cancel touch', 'drag', 'keyboard', 'touch', 'mouse']) {
    testWidgets('compact Tools uses only the current target after $route', (tester) async {
      await openCanvas(tester, size: const Size(375, 800), settings: const DeviceSettings(compact: true));
      final id = addText('River', at: const Offset(87.5, 350), width: 200);
      final tools = find.byTooltip(RegExp('^Tools,')).hitTestable();
      CompactDock dock() => tester.widget<CompactDock>(find.byType(CompactDock));
      await tester.tap(tools);
      await frames(tester);
      await tester.tap(find.byTooltip('Select').hitTestable());
      await frames(tester);
      await press(tester, const Offset(127.5, 366), kind: PointerDeviceKind.touch);
      expect(onlyText(tester).selected, isTrue);
      final validTap = route == 'mouse' || route == 'touch';
      if (route != 'keyboard') {
        final gesture = await tester.startGesture(tester.getCenter(tools),
            kind: route.endsWith('touch') ? PointerDeviceKind.touch : PointerDeviceKind.mouse,
            buttons: route.startsWith('secondary') ? kSecondaryButton : kPrimaryButton);
        await tester.pump(const Duration(milliseconds: 80));
        if (route.startsWith('cancel')) {
          await gesture.cancel();
        } else {
          if (route == 'drag') await gesture.moveBy(const Offset(80, -100));
          await gesture.up();
        }
        await frames(tester);
      }
      if (!validTap) {
        expect(find.byTooltip('Text'), findsNothing);
        expect(dock().controls.toolsText, isNull);
        if (route != 'keyboard') {
          await key(tester, LogicalKeyboardKey.escape);
          expect(onlyText(tester).selected, isFalse);
        }
        for (var i = 0; i < 40 && !dock().focus.hasPrimaryFocus; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(dock().focus.hasPrimaryFocus, isTrue);
        expect(onlyText(tester).selected, route == 'keyboard');
        await key(tester, route.endsWith('Space') ? LogicalKeyboardKey.space : LogicalKeyboardKey.enter);
      }
      await tester.tap(find.byTooltip('Text').hitTestable());
      await frames(tester);
      await tester.tap(find.byTooltip('Background: Yellow').hitTestable());
      await frames(tester);
      expect(core.textEmbed(id: id)!.background, validTap || route == 'keyboard' ? DrawingPresets.yellow : null);
    });
  }

  for (final clear in [false, true]) {
    for (final width in [375.0, 820.0]) {
      for (final active in [true, false]) {
        testWidgets('compact Tools at $width keeps the box for Text colors, editing=$active clear=$clear', (tester) async {
          await openCanvas(tester, size: Size(width, 800), settings: const DeviceSettings(compact: true));
          final id = addText('River', at: Offset(width / 2 - 100, 350), width: 200);
          if (clear) expect(core.setTextBackground(id: id, background: DrawingPresets.yellow), isTrue);
          await key(tester, LogicalKeyboardKey.keyS);
          await press(tester, Offset(width / 2 - 60, 366), times: active ? 2 : 1);
          if (active) {
            await type(tester, 'River bank');
          } else {
            expect(onlyText(tester).selected, isTrue);
          }
          await tester.tap(find.byTooltip(RegExp('^Tools,')));
          await frames(tester);
          await tester.tap(find.byTooltip('Text'));
          await frames(tester);
          await tester.tap(find.byTooltip(clear ? 'Background: None' : 'Background: Yellow'));
          await frames(tester);
          final words = active ? 'River bank' : 'River';
          void verify(int? background) {
            final box = core.textEmbed(id: id)!;
            expect((box.text, box.background), (words, background));
          }
          verify(clear ? null : DrawingPresets.yellow);
          core.undo();
          verify(clear ? DrawingPresets.yellow : null);
          core.redo();
          verify(clear ? null : DrawingPresets.yellow);
        });
      }
    }

    testWidgets('Text menu changes an existing background through history and saving, clear=$clear', (tester) async {
      final store = MemoryStore();
      await openCanvas(tester, autosave: Autosave(store));
      const original = '**River**';
      const edited = '**River** bank';
      final id = addText(original, at: const Offset(200, 200));
      final initial = clear ? DrawingPresets.yellow : null;
      final chosen = clear ? null : DrawingPresets.yellow;
      if (clear) expect(core.setTextBackground(id: id, background: initial), isTrue);
      await key(tester, LogicalKeyboardKey.keyS);
      await press(tester, _box, times: 2);
      await type(tester, edited);
      await tester.pump(Autosave.delay);
      expect(store.saved, greaterThan(0));
      final draft = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
      final preview = (await tester.runAsync(() => core.previewStrokes(bytes: draft, maxPoints: 10)))!;
      expect(preview.embeds.single.text!.text, edited);
      expect(preview.embeds.single.text!.background, initial);

      await tester.tap(find.byTooltip('Text'));
      await frames(tester);
      await tester.tap(find.byTooltip(clear ? 'Background: None' : 'Background: Yellow'));
      await frames(tester);
      final count = store.saved;
      await tester.pump(Autosave.delay);
      expect(store.saved, greaterThan(count));
      expect(core.textEmbed(id: id)!.background, chosen);
      expect(core.textEmbed(id: id)!.text, edited);
      core.undo();
      expect(core.textEmbed(id: id)!.background, initial);
      expect(core.textEmbed(id: id)!.text, edited);
      core.redo();
      expect(core.textEmbed(id: id)!.background, chosen);
      final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
      final committed = (await tester.runAsync(() => core.previewStrokes(bytes: saved, maxPoints: 10)))!.embeds.single;
      final box = preview.embeds.single;
      expect((box.pageWidth, box.right - box.left, box.bottom - box.top),
          (committed.pageWidth, committed.right - committed.left, committed.bottom - committed.top));
      core.loadScene(seed: BigInt.zero, strokes: 0);
      await tester.runAsync(() => core.openDocument(bytes: saved));
      final reopened = core.textEmbed(id: core.listEmbeds().single.id)!;
      expect(reopened.text, edited);
      expect(reopened.background, chosen);
    });
  }

  testWidgets('a pause in typing saves the words of a new box, and nothing on the screen or in the history notices', (tester) async {
    final store = MemoryStore();
    await openCanvas(tester, autosave: Autosave(store));
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    const composing = TextEditingValue(text: 'Some wor',
        selection: TextSelection.collapsed(offset: 8), composing: TextRange(start: 5, end: 8));
    tester.testTextInput.updateEditingValue(composing);
    await frames(tester);
    final (state, place) = (tester.state<EditableTextState>(find.byType(EditableText)), tester.getRect(field));
    tester.testTextInput.log.clear();
    expect(store.saved, 0);
    await tester.pump(Autosave.delay);
    expect((store.saved, await _saved(tester)), (1, 'Some wor'));
    await frames(tester);
    expect(_typing(tester).controller!.value, composing, reason: 'the input method goes on with its word');
    expect(tester.testTextInput.log.map((call) => call.method), isNot(contains('TextInput.setEditingState')));
    expect(tester.state<EditableTextState>(find.byType(EditableText)), same(state));
    expect((tester.getRect(field), _typing(tester).focusNode!.hasFocus), (place, true));
    expect((_shown, core.canUndo()), ('', false));

    await type(tester, ' ');
    await tester.pump(Autosave.delay);
    expect((store.saved, await _saved(tester)), (2, ''));
    await type(tester, 'Some words');
    await tester.pump(Autosave.delay);
    await key(tester, LogicalKeyboardKey.escape);
    expect((_shown, await _saved(tester)), ('Some words', 'Some words'));
    core.undo();
    expect((core.listEmbeds().length, core.canUndo(), await _saved(tester)), (0, false, ''));
  });

  testWidgets('a pause in changing a box saves its new words, and the session stays one undo step', (tester) async {
    final store = MemoryStore();
    await openCanvas(tester, autosave: Autosave(store));
    await _open(tester, 'Hello');
    for (final words in ['Hello there', 'Hello there, you']) {
      await type(tester, words);
      await tester.pump(Autosave.delay);
      expect((_shown, await _saved(tester)), ('Hello', words));
    }
    expect(store.saved, 2);
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(_typing(tester).controller!.text, isNot('Hello there, you'), reason: 'undo works in the field');
    await type(tester, 'Hello again');
    await press(tester, _outside);
    expect((_shown, await _saved(tester)), ('Hello again', 'Hello again'));
    core.undo();
    expect((_shown, await _saved(tester)), ('Hello', 'Hello'));
    core.undo();
    expect(core.canUndo(), isFalse);
  });

  testWidgets('a new box that was saved and then emptied leaves no box in the file', (tester) async {
    await openCanvas(tester, autosave: Autosave(MemoryStore()));
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    await type(tester, 'Hello');
    await tester.pump(Autosave.delay);
    expect(await _saved(tester), 'Hello');
    await type(tester, '');
    await key(tester, LogicalKeyboardKey.escape);
    await tester.pump(Autosave.delay);
    expect((_shown, await _saved(tester)), ('', ''));
  });

  testWidgets('typing that never pauses is saved within ten seconds', (tester) async {
    final store = MemoryStore();
    await openCanvas(tester, autosave: Autosave(store));
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    var typed = '';
    var tenths = 0;
    while (store.saved == 0 && tenths < 200) {
      typed = 'word ${tenths ~/ 4}';
      await type(tester, typed);
      tenths += 4;
    }
    expect(tenths, inInclusiveRange(90, 104));
    expect(await _saved(tester), startsWith('word '));
    await key(tester, LogicalKeyboardKey.escape);
    await tester.pump(Autosave.longestWait);
  });

  testWidgets('words that cannot be stored yet stay in the field, with a message', (tester) async {
    await openCanvas(tester);
    await _open(tester, 'Hello');
    await type(tester, 'Hello there');
    core.pointerDown(id: BigInt.from(9), x: 900, y: 600, tUs: BigInt.zero);
    await key(tester, LogicalKeyboardKey.escape);
    expect((_typing(tester).controller!.text, _shown), ('Hello there', 'Hello'));
    expect(find.text("Canvelis couldn't change this text box."), findsOneWidget);
    await type(tester, '');
    await key(tester, LogicalKeyboardKey.escape);
    expect((field.evaluate().length, _shown), (1, 'Hello'), reason: 'deleting an emptied box waits too');
    await type(tester, 'Hello there');
    core.cancelStroke();
    await key(tester, LogicalKeyboardKey.escape);
    expect((field.evaluate().length, _shown), (0, 'Hello there'));
    await press(tester, _box, times: 2);
    await key(tester, LogicalKeyboardKey.escape);
    expect(field, findsNothing, reason: 'nothing changed is no refusal');
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a press on the bar of a pinned page ends typing before the page is held', (tester) async {
    await openCanvas(tester);
    final page = core.addWeb(name: 'a', address: 'https://a.example/', rect: [700, 100, 400, 300])!;
    core.pinWeb(id: page, shown: [700, 100, 400, 300], png: await webPicturePng(tester));
    await _open(tester, 'Hello');
    await type(tester, 'Hello there');
    final bar = tester.getCenter(pillOf(page));
    await press(tester, bar, to: bar.translate(60, 0));
    expect((field.evaluate().length, _shown), (0, 'Hello there'));
    core.undo();
    expect(_shown, 'Hello there', reason: 'the last step moved the page');
    core.undo();
    expect(_shown, 'Hello');
  });

  testWidgets('a press in a side panel ends typing, as one on the canvas does', (tester) async {
    core.newConfiguredCanvas(config: const core.NewCanvasConfig(
      spaceKind: core.SpaceKind.pages,
      pageWidthMm: 210,
      pageHeightMm: 297,
      infiniteZoom: true,
      defaultPaper: core.PaperSpecOut(pattern: core.PaperPattern.blank, paperColor: 0xFFFFFFFF, basePattern: core.PaperPattern.blank,
          spacingMm: 7, marginEnabled: false, marginMm: 25, lineColor: 0xFF888888, imageCoverFit: false),
      cover: core.CoverSpecOut(hasCover: false, showTitle: false),
      assets: [],
    ));
    core.addPage(afterActive: true);
    await openCanvas(tester, blank: false);
    await tester.tap(find.byTooltip('More'));
    await frames(tester);
    await tester.tap(find.text('Pages').first);
    await frames(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(500, 300));
    await type(tester, 'Hello');
    await tester.tap(find.byTooltip('Previous page'));
    await frames(tester);
    expect((field.evaluate().length, _shown), (0, 'Hello'));
  });

  testWidgets('line ends of pasted text are plain ones, and the caret stays at its letter', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    await type(tester, '# Title\r\n---\r\n- one\r\n```\r\nlet x;\r\n```\r\nold\rend');
    expect(_typing(tester).controller!.text, '# Title\n---\n- one\n```\nlet x;\n```\nold\nend');
    tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: 'a\r\nb\r\nc', selection: TextSelection(baseOffset: 3, extentOffset: 6)));
    await frames(tester);
    expect(_typing(tester).controller!.value,
        const TextEditingValue(text: 'a\nb\nc', selection: TextSelection(baseOffset: 2, extentOffset: 4)));
    await key(tester, LogicalKeyboardKey.escape);
    expect(_shown, 'a\nb\nc');
  });
}
