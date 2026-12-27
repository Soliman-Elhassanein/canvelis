import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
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
