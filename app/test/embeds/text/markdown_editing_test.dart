import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/canvas/render/text_boxes.dart';
import 'package:canvelis/canvas/render/text_marks.dart';
import 'package:canvelis/embeds/markdown_edit.dart';
import 'package:canvelis/embeds/text_typing.dart';
import 'package:canvelis/export/markdown_page.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  TextEditingValue range(String text, [int start = 0, int? end]) => TextEditingValue(
    text: text, selection: TextSelection(baseOffset: start, extentOffset: end ?? text.length),
  );

  test('the typing revision count follows text changes only', () {
    final page = TypedText(isPage: true, text: 'abc def', color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    final editor = page.typing;
    final before = editor.revisions;
    editor.selection = const TextSelection(baseOffset: 0, extentOffset: 3);
    expect(editor.revisions, before);
    editor.text = 'abd def';
    editor.text = 'abc def';
    expect(editor.text, 'abc def');
    expect(editor.revisions, greaterThan(before + 1));
  });

  test('page ownership follows the remaining reference across formula and fence changes', () {
    const dollars = r'$$';
    const picture = '![photo](asset:42)';
    const marked = '**$dollars**\n$picture\n**$dollars**';
    const cleared = '$dollars\n$picture\n$dollars';
    const legacy = '~~~\n$dollars\n~~~\n$cleared';
    expect(formatMarkdown(range(marked), InlineFormat.clear).text, cleared);
    for (final source in [cleared, legacy]) {
      final page = TypedText(isPage: true, images: [42, 43], text: source,
          color: 0xff000000, size: 20, width: 300, wrap: 0);
      addTearDown(page.dispose);
      expect(referencedAssetIds(source), isEmpty);
      expect(page.referencedImages, [42]);
      page.typing.text = '$source\n![other](asset:99)';
      expect(page.referencedImages, [42]);
      page.typing.text = source.replaceFirst(picture, '![example](asset:99)');
      expect(page.referencedImages, isEmpty);
      page.typing.text = '![other](asset:99)';
      expect(page.referencedImages, isEmpty);
    }
  });

  testWidgets('cancelled composition restores the existing page history', (tester) async {
    const photo = '![a](asset:42)';
    final page = TypedText(isPage: true, text: photo, color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    final editor = page.typing;
    editor.value = PageImagePaste(editor.value, const {0: 42});
    page.undo.undo();
    expect(page.undo.value.canRedo, isTrue);
    final composing = TextEditingValue(
      text: '$photo\nX',
      selection: TextSelection.collapsed(offset: photo.length + 2),
      composing: TextRange(start: photo.length + 1, end: photo.length + 2),
    );
    editor.value = composing;
    expect(page.undo.value.canRedo, isFalse);
    page.undo.redo();
    expect(editor.value, composing);
    expect(editor.images, isEmpty);
    editor.value = TextEditingValue(text: photo, selection: TextSelection.collapsed(offset: photo.length));
    expect(page.undo.value.canRedo, isTrue);
    page.undo.redo();
    expect(editor.text, photo);
    expect(editor.images, [42]);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));

  testWidgets('composition restores pending repairs only on cancellation', (tester) async {
    const photo = '![a](asset:42)';
    const broken = '![a](asset:42';
    for (final cancel in [true, false]) {
      final page = TypedText(isPage: true, text: photo, images: [42], color: 0xff000000, size: 20, width: 300, wrap: 0);
      addTearDown(page.dispose);
      final editor = page.typing;
      editor.value = range(broken);
      editor.value = const TextEditingValue(text: 'X', selection: TextSelection.collapsed(offset: 1),
          composing: TextRange(start: 0, end: 1));
      editor.value = const TextEditingValue(text: 'XY', selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2));
      if (!cancel) editor.value = range('XY');
      editor.value = TextEditingValue(text: broken, selection: TextSelection.collapsed(offset: broken.length));
      editor.value = range(photo);
      expect(editor.images, cancel ? [42] : <int>[]);
    }
    await tester.pump(const Duration(milliseconds: 650));
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android}));

  testWidgets('typing then deleting within a page undo group leaves no empty step', (tester) async {
    final page = TypedText(isPage: true, text: 'Base', color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    final editor = page.typing;
    for (final base in ['Base', 'Edited']) {
      editor.value = range(base);
      await tester.pump(const Duration(milliseconds: 650));
      editor.value = range('${base}X');
      expect(page.undo.value.canUndo, isTrue);
      await tester.pump(const Duration(milliseconds: 100));
      editor.value = range(base);
      expect(page.undo.value.canUndo, base == 'Edited');
      await tester.pump(const Duration(milliseconds: 650));
      page.undo.undo();
      expect(editor.text, 'Base');
      expect(page.undo.value.canUndo, isFalse);
      expect(page.undo.value.canRedo, base == 'Edited');
    }
  });

  test('padded image repairs require the surviving original asset token', () {
    const photo = '![a](asset:0042)';
    for (final replacement in ['asset:0042', 'asset:00420', 'asset:0043', '']) {
      final page = TypedText(isPage: true, text: photo, images: [42], color: 0xff000000, size: 20, width: 300, wrap: 0);
      addTearDown(page.dispose);
      final editor = page.typing;
      editor.text = photo.substring(0, photo.length - 1);
      expect(editor.images, isEmpty);
      editor.text = '![a]($replacement';
      editor.text = photo;
      expect(editor.images, replacement == 'asset:0042' ? [42] : <int>[]);
    }
  });

  testWidgets('page typing groups only ordinary edits between ownership changes', (tester) async {
    const photo = '![a](asset:42)';
    final page = TypedText(isPage: true, text: photo, color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    final editor = page.typing;
    editor.value = range('$photo\na');
    editor.value = range('$photo\nab');
    expect(page.undo.value.canUndo, isTrue);
    editor.value = PageImagePaste(editor.value, const {0: 42});
    expect(editor.images, [42]);
    editor.selection = TextSelection.collapsed(offset: editor.text.length);
    editor.value = range('$photo\nabc');
    page.undo.undo();
    expect(editor.text, '$photo\nab');
    expect(editor.images, [42]);
    page.undo.undo();
    expect(editor.text, '$photo\nab');
    expect(editor.images, isEmpty);
    page.undo.undo();
    expect(editor.text, photo);
    expect(page.undo.value.canUndo, isFalse);
    page.undo.redo();
    editor.value = range('$photo\nother');
    expect(page.undo.value.canRedo, isFalse);
    await tester.pump(const Duration(milliseconds: 650));
    page.undo.redo();
    expect(editor.text, '$photo\nother');
    expect(editor.images, isEmpty);
  });

  test('a tagged paste can change page references independently of text and caret', () {
    const photo = '![a](asset:42)';
    final page = TypedText(isPage: true, text: photo, color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    final before = page.typing.value;
    page.typing.value = PageImagePaste(before, const {0: 42});
    final after = page.typing.value;
    expect(after.text, before.text);
    expect(after.selection, before.selection);
    expect(page.referencedImages, [42]);
    page.typing.restore(before);
    expect(page.referencedImages, isEmpty);
    page.typing.restore(after);
    expect(page.referencedImages, [42]);
  });

  test('formatting moves only existing incomplete image references', () {
    const owned = '![a](asset:42)';
    const other = '![b](asset:43)';
    final page = TypedText(isPage: true, images: [42], text: 'Before\n$owned\n$other\nAfter',
        color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    final editor = page.typing;
    editor.text = editor.text.replaceFirst(')', '');
    editor.selection = TextSelection(baseOffset: 0, extentOffset: editor.text.length);
    editor.value = editor.formatted(InlineFormat.bold);
    expect(page.referencedImages, isEmpty);
    expect(editor.text, '**Before**\n![a](asset:42\n$other\n**After**');
    editor.selection = TextSelection.collapsed(offset: editor.text.indexOf('42') + 2);
    editor.text = '**Before**\n$owned\n$other\n**After**';
    expect(page.referencedImages, [42]);
  });

  test('image paste validation follows only the tagged line and ends with the edit', () {
    const photo = '![a](asset:42)';
    final page = TypedText(isPage: true, color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    final incoming = PageImagePaste(range('caption\n$photo'), const {1: 42});
    page.typing.value = incoming.copyWith(text: '~~~\n$photo\n~~~\n$photo');
    expect(page.referencedImages, isEmpty);
    page.typing.value = incoming.copyWith(text: 'caption\n![b](asset:43)\n$photo');
    expect(page.referencedImages, isEmpty);
    page.typing.value = incoming.copyWith(text: '**caption**\n$photo');
    expect(page.referencedImages, [42]);
    page.typing.text = '';
    page.typing.text = photo;
    expect(page.referencedImages, isEmpty);
  });

  test('deleting a duplicate cannot revive a replaced broken token', () {
    const photo = '![a](asset:42)';
    const broken = '![a](asset:42';
    final page = TypedText(isPage: true, images: [42], text: '$photo\n$photo',
        color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    page.typing.text = '$broken\n$photo';
    expect(page.referencedImages, [42]);
    page.typing.text = broken;
    expect(page.referencedImages, isEmpty);
    page.typing.selection = TextSelection(baseOffset: 0, extentOffset: broken.length);
    page.typing.text = photo;
    expect(page.referencedImages, isEmpty);
  });

  test('repair requires an uninterrupted reference to the same asset', () {
    const incomplete = '![a](asset:42';
    const photo = '$incomplete)';
    final page = TypedText(isPage: true, images: [42], text: photo,
        color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    page.typing.text = incomplete;
    expect(page.referencedImages, isEmpty);
    page.typing.text = '$incomplete\n![unrelated](asset:42)';
    expect(page.referencedImages, isEmpty);
    page.typing.text = incomplete;
    page.typing.text = photo;
    expect(page.referencedImages, [42]);
    page.typing.text = incomplete;
    page.typing.text = '![a](asset:43)';
    page.typing.text = photo;
    expect(page.referencedImages, isEmpty);
  });

  test('replacing a selected incomplete image with plain text cannot revive ownership', () {
    const photo = '![a](asset:42)';
    final page = TypedText(isPage: true, images: [42], text: photo,
        color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    page.typing.text = photo.substring(0, photo.length - 1);
    page.typing.selection = TextSelection(baseOffset: 0, extentOffset: page.typing.text.length);
    page.typing.text = photo;
    expect(page.referencedImages, isEmpty);
  });

  test('clearing trailing text retains bold and a working implicit reference', () {
    for (final link in ['[x]', '[x][]']) {
      final source = '**$link y**\n\n[x]: /url';
      final at = source.indexOf('y');
      final cleared = formatMarkdown(range(source, at + 1, at), InlineFormat.clear);
      expect(cleared.text, '[**x**][x] y\n\n[x]: /url');
      expect(cleared.selection.textInside(cleared.text), 'y');
    }
  });

  test('clear removes outer bold without styling reference syntax', () {
    for (final link in ['[x]', '[x][]', '[x][x]']) {
      final source = '**$link**\n\n[x]: /url';
      final cleared = formatMarkdown(range(source, 3, 4), InlineFormat.clear);
      expect(cleared.text, '$link\n\n[x]: /url');
      expect(cleared.selection.textInside(cleared.text), 'x');
    }
  });

  test('a quoted definition resolves a shortcut after bold', () {
    const source = '[x]\n\n> [x]: /url';
    final bold = formatMarkdown(range(source, 1, 2), InlineFormat.bold);
    expect(bold.text, '[**x**][x]\n\n> [x]: /url');
    expect(formatMarkdown(range(bold.text), InlineFormat.clear).text, '[x][x]\n\n> [x]: /url');
  });

  test('only changed displays with a live definition get an explicit key', () {
    const source = '[x] [x][] [x]\n\n[X]: /url';
    final changed = formatMarkdown(range(source, 6, 1), InlineFormat.bold);
    expect(changed.text, '[**x**][x] [**x**][x] [x]\n\n[X]: /url');
    expect(changed.selection.baseOffset, greaterThan(changed.selection.extentOffset));
    const example = '[x]\n~~~\n[x]: /url\n~~~';
    expect(formatMarkdown(range(example, 1, 2), InlineFormat.bold).text, '[**x**]\n~~~\n[x]: /url\n~~~');
  });

  for (final link in ['[x][]', '[x]']) {
    test('formatting $link keeps the original reference key across export', () async {
      final source = '$link\n\n[x]: /url';
      const bold = '[**x**][x]\n\n[x]: /url';
      final next = formatMarkdown(range(source, 1, 2), InlineFormat.bold);
      expect(next.text, bold);
      expect(next.selection.textInside(next.text), 'x');
      expect(formatMarkdown(next, InlineFormat.clear).text, '[x][x]\n\n[x]: /url');
      expect(formatMarkdown(range(source), InlineFormat.clear).text, source);
      final dir = Directory.systemTemp.createTempSync('canvelis_implicit_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/Notes.md');
      final saved = await saveMarkdownPage(pageName: 'Notes', text: next.text, target: MarkdownSaveFile(file.path));
      expect(saved.fail, isNull);
      expect(file.readAsStringSync(), bold);
      final reopened = await importMarkdownPage(filePath: file.path, fileName: 'Notes.md', bytes: file.readAsBytesSync());
      expect(reopened.text, bold);
    });
  }

  for (final (index, source) in [
    '[x][id]\n\n[id]: https://host/a*b*c',
    '[x][a*b*c]\n\n[a*b*c]: https://host/path',
    '[x][id]\n\n[id]:\n  https://host/a*b*c',
  ].indexed) {
    test('reference $index survives clearing, UTF-8 export and import', () async {
      expect(formatMarkdown(range(source), InlineFormat.clear).text, source);
      final bold = formatMarkdown(range(source, 1, 2), InlineFormat.bold);
      expect(bold.text, source.replaceFirst('[x]', '[**x**]'));
      expect(formatMarkdown(range(bold.text), InlineFormat.clear).text, source);
      final result = formatMarkdown(range('**bold**\n$source'), InlineFormat.clear);
      expect(result.text, 'bold\n$source');
      final directory = Directory.systemTemp.createTempSync('canvelis_reference_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/example.md');
      final saved = await saveMarkdownPage(pageName: 'example', text: result.text, target: MarkdownSaveFile(file.path));
      expect(saved.fail, isNull);
      expect(file.readAsBytesSync(), orderedEquals(utf8.encode('bold\n$source')));
      final read = await importMarkdownPage(fileName: 'example.md', filePath: file.path, bytes: file.readAsBytesSync());
      expect(read.error, isNull);
      expect(read.text, result.text);
    });
  }

  test('an empty definition does not consume a code fence or a standalone image', () {
    const source = '[id]:\n~~~\n**literal**\n~~~\n[photo]:\n![photo](asset:42)';
    expect(formatMarkdown(range(source), InlineFormat.clear).text, source);
    expect(referencedAssetIds(source), [42]);
  });

  test('strike beside a literal tilde cannot turn a following picture into code', () {
    const source = '~abc\n![photo](asset:42)';
    final next = formatMarkdown(range(source, 1, 4), InlineFormat.strike);
    expect(next.text, '~<s>abc</s>\n![photo](asset:42)');
    expect(referencedAssetIds(next.text), [42]);
    expect(formatMarkdown(next, InlineFormat.strike).text, source);
  });

  test('a legacy fence keeps only referenced images already owned by the page', () {
    final page = TypedText(isPage: true, images: [42, 43], text: '~~~md\n![photo](asset:42)\n![example](asset:44)\n~~~',
        color: 0xff000000, size: 20, width: 300, wrap: 0);
    addTearDown(page.dispose);
    expect(referencedAssetIds(page.typing.text), isEmpty);
    expect(page.referencedImages, [42]);
    page.typing.text = '~~~md\n![example](asset:44)\n~~~';
    expect(page.referencedImages, isEmpty);
  });

  for (final literal in ['[x](https://host/a(b(c))*d*e)', '<custom title="a*b*c">text</custom>']) {
    test('clear preserves $literal', () {
      expect(formatMarkdown(range(literal), InlineFormat.clear).text, literal);
      expect(formatMarkdown(range('$literal **yes**'), InlineFormat.clear).text, '$literal yes');
    });
  }

  for (final (source, from, to, inserted, expected) in [
    ('**one two**', 5, 5, '\n', '**one**\n **two**'),
    ('**one two**', 6, 6, '\n', '**one** \n**two**'),
    ('**one two**', 2, 9, 'X\n Y', '**X**\n **Y**'),
    ('**a<u>b</u>c**', 7, 7, '\n', '**a<u>b</u>**\n**c**'),
    ('**a<u>b</u>c**', 6, 6, '\n', '**a**\n**<u>b</u>c**'),
  ]) {
    test('line break at $from in $source balances each nonempty run', () async {
      final next = const MarkdownBoundaries().formatEditUpdate(range(source, from, to), TextEditingValue(
        text: source.replaceRange(from, to, inserted), selection: TextSelection.collapsed(offset: from + inserted.length),
      ));
      expect(next.text, expected);
      for (final line in textLines(next.text)) {
        for (final part in textParts(next.text, line)) {
          if (part.marks & greyMark != 0 || next.text.substring(part.start, part.end).trim().isEmpty) continue;
          expect(part.marks & boldText, boldText);
        }
      }
      final dir = Directory.systemTemp.createTempSync('canvelis_break_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/Notes.md');
      final result = await saveMarkdownPage(pageName: 'Notes', text: next.text, target: MarkdownSaveFile(file.path));
      expect(result.fail, isNull);
      expect(file.readAsStringSync(), expected);
    });
  }

  test('a backslash before a non-ASCII grapheme leaves the whole grapheme available for bold', () {
    const words = r'\📝';
    final result = formatMarkdown(range(words), InlineFormat.bold);
    expect(result.text, r'**\📝**');
    expect(utf8.decode(utf8.encode(result.text)), result.text);
    expect(formatMarkdown(result, InlineFormat.clear).text, words);
  });

  test('clearing ignores markup-like punctuation in link destinations and escapes', () {
    const url = '[x](https://host/a*b*c)';
    const escaped = r'\*x\*';
    expect(formatMarkdown(range(url), InlineFormat.clear).text, url);
    expect(formatMarkdown(range(escaped, 2, 3), InlineFormat.clear).text, escaped);
    final mixed = '$url **bold** $escaped';
    expect(formatMarkdown(range(mixed), InlineFormat.clear).text, '$url bold $escaped');
  });

  for (final fence in ['~~~', '````']) {
    test('clear skips code in $fence and handles a shorter inner delimiter', () {
      final code = '${fence}md\n**x**\n```\n**still code**\n$fence';
      final source = '**before**\n$code\n**after**';
      expect(formatMarkdown(range(source), InlineFormat.clear).text, 'before\n$code\nafter');
    });
  }

  test('formatting a word next to inline code preserves code and its enclosing underline', () {
    const source = '<u>left `code`</u>';
    final next = formatMarkdown(range(source, 3, 7), InlineFormat.bold);
    expect(next.text, '<u>**left** `code`</u>');
    expect(next.selection.textInside(next.text), 'left');
    final code = textParts(next.text, textLines(next.text).single).singleWhere((p) => p.marks & codeText != 0);
    expect(code.marks & underlineText, underlineText);
  });

  for (final (from, to, replacement, expected) in [
    (0, 5, 'X', '**X**'),
    (2, 7, 'X', '**X**'),
    (0, 7, 'X', 'X'),
    (2, 5, 'X\nY', '**X**\n**Y**'),
    (2, 5, 'X\n\nY', '**X**\n\n**Y**'),
    (3, 4, 'X\nY', '**aX**\n**Yc**'),
  ]) {
    test('formatted paste over [$from, $to) produces $expected', () {
      final before = range('**abc**', from, to);
      final pasted = TextEditingValue(
        text: before.text.replaceRange(from, to, replacement),
        selection: TextSelection.collapsed(offset: from + replacement.length),
      );
      final result = const MarkdownBoundaries().formatEditUpdate(before, pasted);
      expect(result.text, expected);
      expect(result.selection.extentOffset, expected.lastIndexOf(replacement.characters.last) + 1);
    });
  }

  test('hiding delimiters moves the caret inside and leaves active composition alone', () {
    final editor = MarkdownTyping('**abc**', color: Colors.black, size: 20);
    addTearDown(editor.dispose);
    editor.showMarkdown = true;
    editor.selection = const TextSelection.collapsed(offset: 1);
    editor.showMarkdown = false;
    expect(editor.selection.extentOffset, 2);
    editor.showMarkdown = true;
    expect(editor.selection.extentOffset, 1);
    editor.showMarkdown = false;
    final at = editor.selection.extentOffset;
    editor.value = TextEditingValue(text: editor.text.replaceRange(at, at, 'X'),
        selection: TextSelection.collapsed(offset: at + 1));
    expect(editor.text, '**Xabc**');
    editor.value = TextEditingValue(text: editor.text.replaceRange(at + 1, at + 1, '文'),
        selection: TextSelection.collapsed(offset: at + 2), composing: TextRange(start: at + 1, end: at + 2));
    final during = editor.value;
    editor.showMarkdown = true;
    editor.showMarkdown = false;
    expect(editor.value, during);
    editor.clearComposing();
    expect(editor.text, '**X文abc**');
  });

  test('canvas view switches are independent and reversible', () {
    final items = TextBoxes();
    addTearDown(items.dispose);
    expect(items.showsMarkdown(1), isFalse);
    items.toggleMarkdown(1);
    expect(items.showsMarkdown(1), isTrue);
    expect(items.showsMarkdown(2), isFalse);
    items.toggleMarkdown(2);
    items.toggleMarkdown(1);
    expect(items.showsMarkdown(1), isFalse);
    expect(items.showsMarkdown(2), isTrue);
  });

  for (final page in [true, false]) {
    testWidgets('view toggle preserves focus, selection and formatting history on page=$page', (tester) async {
      final typed = TypedText(text: 'one two', color: 0xff000000, size: 20, width: 300, wrap: 0, isPage: page);
      addTearDown(typed.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: Scaffold(body: Center(child: ListenableBuilder(
          listenable: typed.typing,
          builder: (context, _) => MarkdownField(
            typed: typed, caret: 2, caretColor: Colors.blue, style: textBoxStyle(Colors.black, 20),
            label: 'Test', onDone: () {}, onFull: () => fail('unexpected size limit'),
          ),
        ))),
      ));
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final field = tester.state<EditableTextState>(find.byType(EditableText));
      field.userUpdateTextEditingValue(
        typed.typing.value.copyWith(selection: const TextSelection(baseOffset: 4, extentOffset: 7)),
        SelectionChangedCause.drag,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byTooltip('Bold'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final formatted = typed.typing.value;
      expect(formatted.text, 'one **two**');
      typed.typing.showMarkdown = true;
      await tester.pump();
      expect(typed.focus.hasFocus, isTrue);
      expect(typed.typing.value, formatted);
      typed.undo.undo();
      await tester.pump();
      expect(typed.typing.text, 'one two');
      typed.typing.showMarkdown = false;
      await tester.pump();
      typed.undo.redo();
      await tester.pump();
      expect(typed.typing.text, formatted.text);
      expect(typed.typing.selectedWords(), 'two');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  test('deleting beside hidden tags preserves the pair or removes it with its last grapheme', () {
    const formatter = MarkdownBoundaries();
    const old = TextEditingValue(text: '<u>a📝</u>', selection: TextSelection.collapsed(offset: 10));
    const deleted = TextEditingValue(text: '<u>a📝</u', selection: TextSelection.collapsed(offset: 9));
    final next = formatter.formatEditUpdate(old, deleted);
    expect(next.text, '<u>a</u>');
    expect(next.selection.extentOffset, 4);
    final last = formatter.formatEditUpdate(next, const TextEditingValue(
      text: '<u></u>', selection: TextSelection.collapsed(offset: 3),
    ));
    expect(last.text, isEmpty);
  });

  test('export and import preserve supported inline HTML, literal code and unknown tags', () async {
    final dir = Directory.systemTemp.createTempSync('canvelis_style_');
    addTearDown(() => dir.deleteSync(recursive: true));
    const source = '# **Title**  \n<custom>old</custom>\n```dart\n<u>literal</u>\n```\nمرحبا';
    final value = TextEditingValue(text: source,
        selection: TextSelection(baseOffset: source.lastIndexOf('مرحبا'), extentOffset: source.length));
    final formatted = formatMarkdown(value, InlineFormat.font, color: 0xff13579b);
    expect(formatted.text, source.replaceFirst('مرحبا', '<span style="color: #13579b">مرحبا</span>'));
    final file = File('${dir.path}/Notes.md');
    final saved = await saveMarkdownPage(pageName: 'Notes', text: formatted.text, target: MarkdownSaveFile(file.path));
    expect(saved.fail, isNull);
    expect(file.readAsStringSync(), formatted.text);
    final reopened = await importMarkdownPage(filePath: file.path, fileName: 'Notes.md', bytes: file.readAsBytesSync());
    expect(reopened.error, isNull);
    expect(reopened.text, formatted.text);
  });

  test('source mode and selection belong to one editor', () {
    const source = 'One **two**';
    final box = MarkdownTyping(source, color: Colors.black, size: 20);
    final page = MarkdownTyping(source, color: Colors.black, size: 20);
    addTearDown(box.dispose);
    addTearDown(page.dispose);
    box.selection = const TextSelection(baseOffset: 9, extentOffset: 6);
    final before = box.value;
    expect(box.showMarkdown, isFalse);
    box.showMarkdown = true;
    expect(page.showMarkdown, isFalse);
    expect(box.value, before);
    box.showMarkdown = false;
    expect(box.value, before);
  });

  test('only the selected Unicode range takes the font color and highlight', () {
    const words = 'a 📝مرحبا z';
    final original = TextEditingValue(text: words, selection: TextSelection(baseOffset: words.length - 2, extentOffset: 2));
    final ink = formatMarkdown(original, InlineFormat.font, color: 0xff123456);
    final both = formatMarkdown(ink, InlineFormat.highlight, color: 0xffabcdef);
    expect(both.selection.textInside(both.text), '📝مرحبا');
    expect(both.selection.baseOffset, greaterThan(both.selection.extentOffset));
    final parts = textParts(both.text, textLines(both.text).single).where((p) => p.marks & greyMark == 0).toList();
    expect(parts.first.marks, 0);
    expect(parts.last.marks, 0);
    expect(textBoxStyle(Colors.black, 20, marks: parts[1].marks).color, const Color(0xff123456));
    expect(markBackground(parts[1].marks), 0xffabcdef);
    expect(formatMarkdown(both, InlineFormat.clear).text, words);
  });

  test('formatting leaves composition, split graphemes, links and literal code untouched', () {
    const composing = TextEditingValue(text: 'مرحبا', selection: TextSelection(baseOffset: 0, extentOffset: 5),
        composing: TextRange(start: 0, end: 5));
    expect(formatMarkdown(composing, InlineFormat.bold), composing);
    const partial = TextEditingValue(text: '📝', selection: TextSelection(baseOffset: 0, extentOffset: 1));
    expect(formatMarkdown(partial, InlineFormat.underline), partial);
    const literal = '[link](https://example.org) `<u>code</u>`';
    final selection = TextEditingValue(text: literal, selection: TextSelection(baseOffset: 0, extentOffset: literal.length));
    expect(formatMarkdown(selection, InlineFormat.italic), selection);
  });

  test('mixed multiline formatting keeps code, unsupported HTML, and unselected bold', () {
    const words = '**left middle** right\n`code` <x a="1">\nend';
    final value = TextEditingValue(text: words, selection: TextSelection(baseOffset: 6, extentOffset: words.length));
    final changed = formatMarkdown(value, InlineFormat.clear);
    expect(changed.text, '**left** middle right\n`code` <x a="1">\nend');
    final dashed = formatMarkdown(changed, InlineFormat.dashed);
    expect(dashed.text, contains('`code` <x a="1">'));
    expect(dashed.text, contains('text-decoration: underline dashed'));
    expect(dashed.text, startsWith('**left** '));
  });
}
