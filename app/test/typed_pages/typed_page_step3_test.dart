import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:canvelis/canvas/render/text_marks.dart';
import 'package:canvelis/canvas/render/typed_page_layout.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_clipboard.dart' show PageClipboard;
import 'package:canvelis/embeds/text_typing.dart' show MarkdownTyping;
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/export/markdown_page.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/previews.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';
import '../support/typed_page_images.dart';

String _longDocument(int paragraphs) => [
  '# Wave notes',
  for (var i = 1; i <= paragraphs; i++)
    'Paragraph $i: Measure ten cycles carefully to reduce timing error when finding the wave period and frequency.',
].join('\n\n');

class _PageClipboard implements PageClipboard {
  String? text;
  Uint8List? marker;
  Completer<void>? pending;

  @override
  Future<void> writePageText(String value, Uint8List token) async {
    if (pending != null) await pending!.future;
    text = value;
    marker = Uint8List.fromList(token);
  }

  @override
  Future<(String, Uint8List?)?> readPageText() async => text == null ? null : (text!, marker);
}

Future<void> _checkPictureExport(WidgetTester tester, int pageId, Uint8List bytes, {bool owned = true}) async {
  final page = core.typedPage(id: pageId)!;
  final dir = Directory.systemTemp.createTempSync('image_reference_');
  addTearDown(() => dir.deleteSync(recursive: true));
  final saved = (await tester.runAsync(() => saveMarkdownPage(
    pageName: 'Photo',
    text: page.text,
    target: MarkdownSaveFile('${dir.path}/Photo.md'),
    readAsset: (id) => page.images.contains(id) ? core.imageAssetBytes(assetId: id) : null,
  )))!;
  expect(saved.fail, isNull);
  if (!owned) {
    expect(saved.saved!.imagesFolder, isNull);
    expect(File('${dir.path}/Photo.md').readAsStringSync(), page.text);
    return;
  }
  final picture = Directory(saved.saved!.imagesFolder!).listSync().whereType<File>().single;
  expect(picture.path, endsWith('.png'));
  expect(picture.readAsBytesSync(), orderedEquals(bytes));
  expect(File('${dir.path}/Photo.md').readAsStringSync(), contains('photo.png'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  for (final (kind, initial) in [
    ('page', ''),
    ('keyboard', ''),
    ('focused undo', ''),
    ('focused shortcut', ''),
    ('focused erase', ''),
    ('focused redo', ''),
    ('formatted', ''),
    ('late failure', ''),
    ('late empty', ''),
    ('late previous', ''),
    ('select all', '**Title**'),
    ('identical tagged', ''),
    ('identical pending', ''),
    ('identical branch', ''),
    ('identical branch native', ''),
    ('identical branch composing 100', ''),
    ('identical branch composing 650', ''),
    ('identical branch keyboard', ''),
    ('identical plain', ''),
    ('identical stale', ''),
    ('identical only', ''),
    ('partial', 'old **Title**'),
    ('partial reverse', 'old **Title**'),
    ('partial raw', 'old **Title**'),
    ('partial plain', 'old Title'),
    ('partial untagged', 'old **Title**'),
    ('toolbar', 'replace'),
    ('wrong marker', ''),
    ('external', ''),
    ('replaced clipboard', ''),
    ('manual entry', ''),
    ('plain box', ''),
    ('identical canvas', ''),
    ('caption', ''),
    ('multiple', ''),
    ('inert', ''),
    ('other canvas', ''),
    ('code', '~~~\n\n~~~'),
    ('formula', r'$$' '\n\n' r'$$'),
  ]) {
    testWidgets('copying a Markdown picture into $kind keeps only live page references', (tester) async {
      final clipboard = _PageClipboard();
      await openCanvas(tester, pageClipboard: clipboard);
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.text = (call.arguments as Map)['text'] as String;
          clipboard.marker = null;
        }
        if (call.method == 'Clipboard.getData') return {'text': clipboard.text};
        if (call.method == 'Clipboard.hasStrings') return {'value': clipboard.text != null};
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final asset = await registerPng(tester, await makePng(tester, 93, 57, const Color(0xff26617b)));
      final extra = kind == 'multiple' || kind == 'inert' ? await registerPng(tester, await makePng(tester, 71, 57, const Color(0xff884499))) : null;
      final originals = [asset, ?extra];
      final first = '![photo](asset:$asset)';
      final partial = kind.startsWith('partial');
      final line = switch (kind) {
        _ when partial => '$first\n',
        'caption' || 'formatted' => 'Caption\n$first',
        'multiple' => 'Caption\n$first\n![next](asset:$extra)',
        'inert' => 'Caption\n$first\n~~~\n![next](asset:$extra)\n~~~',
        _ => first,
      };
      final originalText = kind == 'formatted' ? '**Caption**\n$first' : line;
      if (kind.startsWith('late')) clipboard.pending = Completer<void>();
      if (kind == 'late previous') clipboard.text = 'previous';
      var source = core.addTypedPage(name: 'A', text: originalText, images: originals, rect: [180, 220, 360, 300])!;
      final bytes = {for (final id in originals) id: Uint8List.fromList(core.imageAssetBytes(assetId: id)!)};
      coreChanged(tester);
      await frames(tester);
      if (kind == 'external') {
        clipboard.text = line;
      } else {
        if (kind != 'formatted') await pillAction(tester, source, 'Show Markdown');
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, const Offset(222, 245));
        final a = tester.state<EditableTextState>(find.byType(EditableText));
        a.userUpdateTextEditingValue(a.widget.controller.value.copyWith(
          selection: TextSelection(baseOffset: 0, extentOffset: originalText.length),
        ), SelectionChangedCause.drag);
        await frames(tester);
        if (partial || const {'keyboard', 'caption', 'multiple', 'inert'}.contains(kind)) {
          await key(tester, LogicalKeyboardKey.keyC, control: true);
        } else {
          await tester.tap(find.descendant(of: find.byType(TextSelectionToolbar), matching: find.text('Copy')));
          await frames(tester);
        }
        if (kind.startsWith('late')) {
          if (kind == 'late failure') await Clipboard.setData(const ClipboardData(text: 'newer'));
          await key(tester, LogicalKeyboardKey.escape);
          final destination = core.addTypedPage(name: 'B', text: '', images: const [], rect: [660, 220, 360, 300])!;
          coreChanged(tester);
          await frames(tester);
          await pillAction(tester, destination, 'Show Markdown');
          await key(tester, LogicalKeyboardKey.keyT);
          await press(tester, const Offset(702, 245));
          final editor = tester.state<EditableTextState>(find.byType(EditableText)).widget.controller;
          await key(tester, LogicalKeyboardKey.keyV, control: true);
          expect(editor.text, isEmpty);
          await tester.pump(const Duration(seconds: 1));
          clipboard.pending!.completeError(MissingPluginException());
          await frames(tester);
          if (kind == 'late previous') {
            expect(clipboard.text, 'previous');
            expect(editor.text, isEmpty);
            expect(find.text("Canvelis couldn't copy this text."), findsOneWidget);
          } else {
            expect(clipboard.text, kind == 'late failure' ? 'newer' : line);
            expect(editor.text, clipboard.text);
          }
          expect(clipboard.marker, isNull);
          await key(tester, LogicalKeyboardKey.escape);
          return;
        }
        expect(clipboard.text, line);
        expect(clipboard.marker, isNotNull);
        await key(tester, LogicalKeyboardKey.escape);
      }
      if (kind == 'plain box') {
        final box = addText(line, at: const Offset(600, 130), width: 380);
        coreChanged(tester);
        await frames(tester);
        await pillAction(tester, box, 'Show Markdown');
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, const Offset(640, 145));
        final plain = tester.state<EditableTextState>(find.byType(EditableText));
        plain.widget.controller.selection = TextSelection(baseOffset: 0, extentOffset: line.length);
        await key(tester, LogicalKeyboardKey.keyC, control: true);
        expect(clipboard.text, line);
        expect(clipboard.marker, isNull);
        await key(tester, LogicalKeyboardKey.escape);
      }
      if (kind == 'wrong marker') clipboard.marker![0] ^= 1;
      if (kind == 'replaced clipboard') {
        await Clipboard.setData(const ClipboardData(text: 'unrelated'));
        await Clipboard.setData(ClipboardData(text: line));
      }
      if (kind == 'other canvas' || kind == 'identical canvas') {
        core.newCanvas();
        final other = await registerPng(tester, kind == 'identical canvas'
            ? bytes[asset]! : await makePng(tester, 93, 57, const Color(0xff987023)));
        expect(other, asset);
        source = core.addTypedPage(name: 'Other', text: line, images: [other], rect: [180, 220, 360, 300])!;
      }
      final same = kind.startsWith('identical ') && kind != 'identical canvas';
      final baseline = same ? line : initial;
      final target = core.addTypedPage(name: 'B', text: baseline, images: const [], rect: [660, 220, 360, 300])!;
      coreChanged(tester);
      await frames(tester);
      if (kind != 'select all' && (!partial || kind == 'partial raw')) {
        await pillAction(tester, target, 'Show Markdown');
      }
      await key(tester, LogicalKeyboardKey.keyT);
      await press(tester, const Offset(702, 245));
      final b = tester.state<EditableTextState>(find.byType(EditableText));
      final at = initial.indexOf('\n') + 1;
      b.widget.controller.selection = TextSelection.collapsed(offset: at);
      if (kind.startsWith('focused')) await tester.pump(const Duration(seconds: 1));
      if (same) {
        await tester.pump(const Duration(seconds: 1));
        await key(tester, LogicalKeyboardKey.keyA, control: true);
        expect(b.widget.controller.selection.textInside(line), line);
        if (kind == 'identical plain') await Clipboard.setData(ClipboardData(text: line));
        if (kind == 'identical stale') clipboard.marker![0] ^= 1;
        await key(tester, LogicalKeyboardKey.keyV, control: true);
        if (kind != 'identical pending') await tester.pump(const Duration(seconds: 1));
        final editor = b.widget.controller as MarkdownTyping;
        expect(editor.text, line);
        if (kind != 'identical plain' && kind != 'identical stale') {
          expect(editor.images, [asset]);
          expect(b.widget.undoController!.value.canUndo, isTrue);
          if (kind == 'identical tagged') {
            await key(tester, LogicalKeyboardKey.keyZ, control: true);
          } else {
            b.widget.undoController!.undo();
          }
          await frames(tester);
          expect(editor.text, line);
          expect(editor.images, isEmpty);
          expect(b.widget.undoController!.value.canRedo, isTrue);
          if (!kind.startsWith('identical branch')) {
            b.widget.undoController!.redo();
            await frames(tester);
            expect(editor.text, line);
            expect(editor.images, [asset]);
          }
        } else {
          expect(editor.images, isEmpty);
        }
        if (kind != 'identical only') {
          final ownership = kind == 'identical tagged' || kind == 'identical pending' ? [asset] : <int>[];
          final caption = '$line\nCaption';
          final committed = TextEditingValue(text: caption, selection: TextSelection.collapsed(offset: caption.length));
          if (kind.startsWith('identical branch composing')) {
            final channel = SystemChannels.undoManager;
            messenger.setMockMethodCallHandler(channel, (_) async => null);
            final platform = debugDefaultTargetPlatformOverride;
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            try {
              final composing = committed.copyWith(composing: TextRange(start: line.length + 1, end: caption.length));
              tester.testTextInput.updateEditingValue(composing);
              await tester.pump(Duration(milliseconds: kind.endsWith('100') ? 100 : 650));
              await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(
                const MethodCall('UndoManagerClient.handleUndo', ['redo']),
              ), (data) {
                if (data != null) channel.codec.decodeEnvelope(data);
              });
              expect(editor.value, composing);
              expect(editor.images, isEmpty);
              expect(b.widget.undoController!.value.canRedo, isFalse);
              tester.testTextInput.updateEditingValue(committed);
              await tester.pump();
              expect(b.widget.undoController!.value.canRedo, isFalse);
            } finally {
              debugDefaultTargetPlatformOverride = platform;
              messenger.setMockMethodCallHandler(channel, null);
            }
          } else {
            tester.testTextInput.updateEditingValue(committed);
          }
          if (kind.startsWith('identical branch') && !kind.contains('composing')) {
            await tester.pump(const Duration(milliseconds: 100));
            expect(b.widget.undoController!.value.canRedo, isFalse);
            if (kind.endsWith('keyboard')) {
              await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
              await key(tester, LogicalKeyboardKey.keyZ, control: true);
              await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
            } else if (kind.endsWith('native')) {
              UndoManager.client!.handlePlatformUndo(UndoDirection.redo);
            } else {
              b.widget.undoController!.redo();
            }
            expect(editor.text, caption);
            expect(editor.images, isEmpty);
          }
          await tester.pump(const Duration(seconds: 1));
          b.widget.undoController!.undo();
          await frames(tester);
          expect(editor.text, line);
          expect(editor.images, ownership);
          b.widget.undoController!.redo();
          await frames(tester);
          expect(editor.text, '$line\nCaption');
          expect(editor.images, ownership);
        }
      } else if (partial) {
        final end = kind == 'partial plain' ? 6 : 8;
        final reverse = kind == 'partial reverse';
        b.userUpdateTextEditingValue(b.widget.controller.value.copyWith(
          selection: TextSelection(baseOffset: reverse ? end : 0, extentOffset: reverse ? 0 : end),
        ), SelectionChangedCause.drag);
        await frames(tester);
        if (kind == 'partial untagged') await Clipboard.setData(ClipboardData(text: line));
        await key(tester, LogicalKeyboardKey.keyV, control: true);
      } else if (kind == 'select all') {
        await tester.pump(const Duration(seconds: 1));
        await key(tester, LogicalKeyboardKey.keyA, control: true);
        expect(b.widget.controller.selection.textInside(initial), initial);
        await key(tester, LogicalKeyboardKey.keyV, control: true);
      } else if (kind == 'toolbar') {
        b.userUpdateTextEditingValue(b.widget.controller.value.copyWith(
          selection: TextSelection(baseOffset: 0, extentOffset: initial.length),
        ), SelectionChangedCause.drag);
        await frames(tester);
        await tester.tap(find.descendant(of: find.byType(TextSelectionToolbar), matching: find.text('Paste')));
      } else if (kind == 'manual entry') {
        await type(tester, line);
      } else if (kind == 'external') {
        await b.pasteText(SelectionChangedCause.toolbar);
      } else {
        await key(tester, LogicalKeyboardKey.keyV, control: true);
      }
      await frames(tester);
      final expected = switch (kind) {
        'toolbar' || 'select all' || 'identical only' => line,
        _ when same => '$line\nCaption',
        'partial raw' => '${line}tle**',
        'partial plain' => '${line}tle',
        _ when partial => '$line**tle**',
        _ => initial.replaceRange(at, at, line),
      };
      expect(b.widget.controller.text, expected);
      if (kind.startsWith('focused')) {
        await tester.pump(const Duration(seconds: 1));
        if (kind == 'focused erase') {
          await type(tester, '');
        } else if (kind == 'focused shortcut') {
          await key(tester, LogicalKeyboardKey.keyZ, control: true);
        } else {
          b.widget.undoController!.undo();
        }
        await frames(tester);
        expect(b.widget.controller.text, isEmpty);
        if (kind == 'focused redo') {
          b.widget.undoController!.redo();
        } else {
          await Clipboard.setData(ClipboardData(text: line));
          await key(tester, LogicalKeyboardKey.keyV, control: true);
        }
        await frames(tester);
        expect(b.widget.controller.text, line);
      }
      await key(tester, LogicalKeyboardKey.escape);
      final ids = switch (kind) {
        'page' || 'select all' || 'toolbar' || 'keyboard' || 'focused redo' || 'formatted' || 'caption' || 'multiple' => originals,
        'inert' || 'identical tagged' || 'identical pending' || 'identical only' => [asset],
        _ when partial && kind != 'partial untagged' => originals,
        _ => <int>[],
      };
      expect(core.typedPage(id: target)!.images, ids);
      if (kind.startsWith('focused')) {
        final page = core.typedPage(id: target)!;
        final dir = Directory.systemTemp.createTempSync('focused_clip_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/B.md');
        final saved = (await tester.runAsync(() => saveMarkdownPage(
          pageName: 'B', text: page.text, target: MarkdownSaveFile(file.path),
          readAsset: (id) => page.images.contains(id) ? core.imageAssetBytes(assetId: id) : null,
        )))!;
        expect(saved.fail, isNull);
        expect(saved.saved!.imagesFolder, ids.isEmpty ? isNull : isNotNull);
        if (ids.isEmpty) expect(file.readAsStringSync(), line);
      }
      core.undo();
      expect(core.typedPage(id: target)!.text, baseline);
      expect(core.typedPage(id: target)!.images, isEmpty);
      core.redo();
      expect(core.typedPage(id: target)!.images, ids);
      expect(core.deleteEmbed(id: source), isTrue);
      core.undo();
      expect(core.typedPage(id: source), isNotNull);
      core.redo();
      expect(core.typedPage(id: source), isNull);
      for (var round = 0; round < 2; round++) {
        final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 5))))!;
        core.newCanvas();
        await tester.runAsync(() => core.openDocument(bytes: saved));
        expect(core.typedPage(id: target)!.text, expected);
        expect(core.typedPage(id: target)!.images, ids);
        if ((partial || same) && ids.isNotEmpty) await _checkPictureExport(tester, target, bytes[asset]!);
        for (final id in originals) {
          expect(core.imageAssetBytes(assetId: id), ids.contains(id) ? orderedEquals(bytes[id]!) : isNull);
        }
      }
    });
  }

  for (final route in ['keyboard', 'controller', 'native']) {
    for (final delay in [100, 650]) {
      testWidgets('page $route undo and redo after ${delay}ms', (tester) async {
        await openCanvas(tester);
        core.addTypedPage(name: 'History', text: 'Start', images: const [], rect: [180, 220, 420, 300]);
        coreChanged(tester);
        await frames(tester);
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, const Offset(222, 245));
        final field = tester.widget<EditableText>(find.byType(EditableText));
        final history = field.undoController!;
        await tester.pump(const Duration(seconds: 1));
        tester.testTextInput.updateEditingValue(const TextEditingValue(
          text: 'Start here', selection: TextSelection.collapsed(offset: 10),
        ));
        await tester.pump(Duration(milliseconds: delay));
        expect(history.value.canUndo, isTrue);
        if (route == 'keyboard') {
          await key(tester, LogicalKeyboardKey.keyZ, control: true);
        } else if (route == 'native') {
          UndoManager.client!.handlePlatformUndo(UndoDirection.undo);
        } else {
          history.undo();
        }
        expect(field.controller.text, 'Start');
        expect(history.value.canRedo, isTrue);
        history.redo();
        expect(field.controller.text, 'Start here');
        history.undo();
        await type(tester, 'Start over');
        expect(history.value.canRedo, isFalse);
        history.redo();
        await tester.pump(const Duration(seconds: 1));
        expect(field.controller.text, 'Start over');
        await key(tester, LogicalKeyboardKey.escape);
      });
    }
  }

  for (final owned in [true, false]) {
    testWidgets('plain IME cancellation keeps the original picture ownership=$owned', (tester) async {
      await openCanvas(tester);
      final asset = await registerPng(tester, await makePng(tester, 96, 61, const Color(0xff23768b)));
      final bytes = Uint8List.fromList(core.imageAssetBytes(assetId: asset)!);
      final photo = '![photo](asset:$asset)';
      final images = owned ? [asset] : <int>[];
      final page = core.addTypedPage(name: 'Photo', text: photo, images: images, rect: [180, 220, 420, 300])!;
      coreChanged(tester);
      await frames(tester);
      await pillAction(tester, page, 'Show Markdown');
      await key(tester, LogicalKeyboardKey.keyT);
      await press(tester, const Offset(222, 245));
      final field = tester.widget<EditableText>(find.byType(EditableText));
      final editor = field.controller as MarkdownTyping;
      final history = field.undoController!;
      await key(tester, LogicalKeyboardKey.keyA, control: true);
      expect(editor.selection.textInside(editor.text), photo);
      await tester.pump(const Duration(seconds: 1));
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'X', selection: TextSelection.collapsed(offset: 1), composing: TextRange(start: 0, end: 1),
      ));
      await tester.pump(const Duration(milliseconds: 650));
      expect(editor.text, 'X');
      expect(editor.images, isEmpty);
      final caret = TextSelection.collapsed(offset: photo.length);
      tester.testTextInput.updateEditingValue(TextEditingValue(text: photo, selection: caret));
      await tester.pump(const Duration(milliseconds: 650));
      expect(editor.text, photo);
      expect(editor.selection, caret);
      expect(editor.value.composing.isCollapsed, isTrue);
      expect(editor.images, images);
      expect(history.value.canUndo, isFalse);
      expect(history.value.canRedo, isFalse);
      await key(tester, LogicalKeyboardKey.escape);
      expect(core.typedPage(id: page)!.images, images);
      await _checkPictureExport(tester, page, bytes, owned: owned);
      for (var round = 0; round < 2; round++) {
        final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 5))))!;
        core.newCanvas();
        await tester.runAsync(() => core.openDocument(bytes: saved));
        final reopened = core.typedPage(id: page)!;
        expect(reopened.text, photo);
        expect(reopened.images, images);
        expect(core.imageAssetBytes(assetId: asset), owned ? orderedEquals(bytes) : isNull);
        await _checkPictureExport(tester, page, bytes, owned: owned);
      }
    });
  }

  for (final (owned, joined) in [(true, false), (false, false), (true, true), (false, true)]) {
    testWidgets('bold around a repaired Markdown image preserves ownership=$owned joined=$joined', (tester) async {
      await openCanvas(tester);
      final asset = await registerPng(tester, await makePng(tester, 96, 61, const Color(0xff23768b)));
      final bytes = Uint8List.fromList(core.imageAssetBytes(assetId: asset)!);
      final photo = '![photo](asset:$asset)';
      final removed = joined ? '\n' : ')';
      final source = joined ? 'Before\n$photo' : 'Before\n$photo\nAfter';
      final page = core.addTypedPage(name: 'Photo', text: source, images: owned ? [asset] : [],
          rect: [180, 220, 420, 300])!;
      coreChanged(tester);
      await frames(tester);
      await pillAction(tester, page, 'Show Markdown');
      await key(tester, LogicalKeyboardKey.keyT);
      await press(tester, const Offset(222, 245));
      final field = tester.state<EditableTextState>(find.byType(EditableText));
      final editor = field.widget.controller as MarkdownTyping;
      editor.selection = TextSelection.collapsed(offset: source.indexOf(removed) + 1);
      await tester.pump(const Duration(seconds: 1));
      await key(tester, LogicalKeyboardKey.backspace);
      final broken = source.replaceFirst(removed, '');
      expect(editor.text, broken);
      await tester.pump(const Duration(seconds: 1));
      field.userUpdateTextEditingValue(editor.value.copyWith(
        selection: TextSelection(baseOffset: 0, extentOffset: broken.length),
      ), SelectionChangedCause.drag);
      await frames(tester);
      await tester.tap(find.byTooltip('Bold'));
      await tester.pump(const Duration(seconds: 1));
      final expected = joined ? '**Before**\n$photo' : '**Before**\n$photo\n**After**';
      expect(editor.text, expected.replaceFirst(removed, ''));
      expect(editor.images, isEmpty);
      field.widget.undoController!.undo();
      await frames(tester);
      expect(editor.text, broken);
      field.widget.undoController!.redo();
      await frames(tester);
      expect(editor.text, expected.replaceFirst(removed, ''));
      editor.selection = TextSelection.collapsed(offset: expected.indexOf(removed));
      await type(tester, expected);
      expect(editor.images, owned ? [asset] : <int>[]);
      await tester.pump(const Duration(seconds: 1));
      field.widget.undoController!.undo();
      await frames(tester);
      expect(editor.text, expected.replaceFirst(removed, ''));
      expect(editor.images, isEmpty);
      field.widget.undoController!.redo();
      await frames(tester);
      expect(editor.text, expected);
      expect(editor.images, owned ? [asset] : <int>[]);
      await key(tester, LogicalKeyboardKey.escape);
      for (var round = 0; round < 2; round++) {
        final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 5))))!;
        core.newCanvas();
        await tester.runAsync(() => core.openDocument(bytes: saved));
        expect(core.typedPage(id: page)!.text, expected);
        expect(core.typedPage(id: page)!.images, owned ? [asset] : <int>[]);
        expect(core.imageAssetBytes(assetId: asset), owned ? orderedEquals(bytes) : isNull);
        if (owned) await _checkPictureExport(tester, page, bytes);
      }
    });
  }

  for (final mode in ['repair', 'undo repair', 'incomplete', 'removed', 'duplicate', 'duplicate first deletion', 'padded', 'padded removed']) {
    testWidgets('Show Markdown retains only the original picture through $mode', (tester) async {
      await openCanvas(tester);
      final id = await registerPng(tester, await makePng(tester, 96, 61, const Color(0xff23768b)));
      final initial = '![photo](asset:$id)';
      final padded = mode.startsWith('padded');
      final photo = padded ? '![photo](asset:0$id)' : initial;
      final duplicate = mode.startsWith('duplicate');
      final page = core.addTypedPage(name: 'Photo', text: duplicate ? '$photo\n$photo' : initial, images: [id], rect: [180, 220, 360, 300])!;
      final bytes = Uint8List.fromList(core.imageAssetBytes(assetId: id)!);
      coreChanged(tester);
      await frames(tester);
      await pillAction(tester, page, 'Show Markdown');
      await key(tester, LogicalKeyboardKey.keyT);
      await press(tester, const Offset(222, 245));
      final field = tester.state<EditableTextState>(find.byType(EditableText));
      final editor = field.widget.controller;
      Future<void> deleteSecondLine(int at) async {
        editor.selection = TextSelection(baseOffset: at, extentOffset: editor.text.length);
        await frames(tester);
        await key(tester, LogicalKeyboardKey.backspace);
      }
      if (padded) {
        await type(tester, photo);
        expect((editor as MarkdownTyping).images, [id]);
      }
      if (mode == 'duplicate first deletion') await deleteSecondLine(photo.length);
      editor.selection = TextSelection.collapsed(offset: photo.length);
      await tester.pump(const Duration(seconds: 1));
      await key(tester, LogicalKeyboardKey.backspace);
      final broken = photo.substring(0, photo.length - 1);
      if (mode == 'duplicate') {
        expect(editor.text, '$broken\n$photo');
        await deleteSecondLine(broken.length);
      }
      expect(editor.text, broken);
      await tester.pump(const Duration(seconds: 1));
      if (mode == 'undo repair') {
        field.widget.undoController!.undo();
        await frames(tester);
      } else if (mode != 'incomplete') {
        if (mode.endsWith('removed')) await type(tester, '');
        await type(tester, photo);
      }
      final keep = duplicate || mode == 'repair' || mode == 'undo repair' || mode == 'padded';
      final expected = mode == 'incomplete' ? broken : '$photo\nCaption';
      if (mode != 'incomplete') await type(tester, expected);
      await key(tester, LogicalKeyboardKey.escape);
      for (var round = 0; round < 2; round++) {
        final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 5))))!;
        core.newCanvas();
        await tester.runAsync(() => core.openDocument(bytes: saved));
        expect(core.typedPage(id: page)!.text, expected);
        expect(core.typedPage(id: page)!.images, keep ? [id] : <int>[]);
        expect(core.imageAssetBytes(assetId: id), keep ? orderedEquals(bytes) : isNull);
        if (keep) await _checkPictureExport(tester, page, bytes);
      }
    });
  }

  for (final scenario in ['strike', 'legacy fence', 'clear formula', 'legacy formula']) {
    testWidgets('owned PNG survives two round trips until removed, $scenario', (tester) async {
      await openCanvas(tester);
      final asset = await registerPng(tester, await makePng(tester, 91, 53, const Color(0xff347ac9)));
      final photo = '![photo](asset:$asset)';
      const dollars = r'$$';
      final formula = '$dollars\n$photo\n$dollars';
      final legacy = '~~~\n$dollars\n~~~\n$formula';
      final (initial, changed) = switch (scenario) {
        'strike' => ('~abc\n$photo', '~<s>abc</s>\n$photo'),
        'legacy fence' => ('~~~md\n$photo\n~~~\nold', '~~~md\n$photo\n~~~\nnew'),
        'clear formula' => ('**$dollars**\n$photo\n**$dollars**', formula),
        _ => (legacy, 'edited\n$legacy'),
      };
      final id = core.addTypedPage(name: 'Photo', text: initial, images: [asset], rect: [200, 180, 420, 280])!;
      final original = Uint8List.fromList(core.imageAssetBytes(assetId: asset)!);
      expect(original, isNotEmpty);
      coreChanged(tester);
      await frames(tester);
      Future<void> editAndReopen(String expected, {bool first = false, bool deleted = false}) async {
        final images = deleted ? <int>[] : [asset];
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, const Offset(242, 205));
        final editor = tester.state<EditableTextState>(find.byType(EditableText));
        final controller = editor.widget.controller;
        if (first && (scenario == 'strike' || scenario == 'clear formula')) {
          final strike = scenario == 'strike';
          final selection = strike ? const TextSelection(baseOffset: 1, extentOffset: 4)
              : TextSelection(baseOffset: 0, extentOffset: initial.length);
          editor.userUpdateTextEditingValue(controller.value.copyWith(selection: selection), SelectionChangedCause.drag);
          await frames(tester);
          expect(controller.selection, selection);
          final action = find.byTooltip(strike ? 'Strikethrough' : 'Clear formatting');
          expect(action.hitTestable(), findsOneWidget);
          await tester.tap(action);
        } else {
          controller.value = TextEditingValue(text: expected, selection: TextSelection.collapsed(offset: expected.length));
        }
        await frames(tester);
        await key(tester, LogicalKeyboardKey.escape);
        expect(core.typedPage(id: id)!.text, expected);
        expect(core.typedPage(id: id)!.images, images);
        if (first) {
          core.undo();
          expect(core.typedPage(id: id)!.text, initial);
          expect(core.typedPage(id: id)!.images, [asset]);
          core.redo();
          expect(core.typedPage(id: id)!.text, expected);
          expect(core.typedPage(id: id)!.images, [asset]);
        }
        final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 5))))!;
        core.newCanvas();
        await tester.runAsync(() => core.openDocument(bytes: bytes));
        coreChanged(tester);
        await frames(tester);
        expect(core.typedPage(id: id)!.text, expected);
        expect(core.typedPage(id: id)!.images, images);
        expect(core.imageAssetBytes(assetId: asset), deleted ? isNull : orderedEquals(original));
      }
      await editAndReopen(changed, first: true);
      await editAndReopen('photo\n$photo');
      await editAndReopen('photo', deleted: true);
    });
  }

  testWidgets('More offers Continuous, A4, and Letter using PageSizePreset dimensions', (tester) async {
    await openCanvas(tester);
    await openPageMenu(tester);
    expect(find.byKey(const ValueKey('text-choice-continuous')), findsOneWidget);
    expect(find.byKey(const ValueKey('text-choice-a4')), findsOneWidget);
    expect(find.byKey(const ValueKey('text-choice-letter')), findsOneWidget);
    expect(find.text('Open .md'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('text-choice-a4')));
    await frames(tester);
    await press(tester, const Offset(160, 120));
    await type(tester, 'A4 page');
    await key(tester, LogicalKeyboardKey.escape);
    final a4Id = core.listEmbeds().single.id;
    final a4 = core.typedPage(id: a4Id)!;
    expect(a4.paperWidthMm, PageSizePreset.a4.shortMm);
    expect(a4.paperHeightMm, PageSizePreset.a4.longMm);

    core.newCanvas();
    coreChanged(tester);
    await frames(tester);
    await openPageMenu(tester);
    await tester.tap(find.byKey(const ValueKey('text-choice-letter')));
    await frames(tester);
    await press(tester, const Offset(160, 120));
    await type(tester, 'Letter page');
    await key(tester, LogicalKeyboardKey.escape);
    final letterId = core.listEmbeds().single.id;
    final letter = core.typedPage(id: letterId)!;
    expect(letter.paperWidthMm, PageSizePreset.letter.shortMm);
    expect(letter.paperHeightMm, PageSizePreset.letter.longMm);
  });

  test('A4 pagination splits strictly at line boundaries, handles RTL, and updates incrementally', () {
    final width = typedPagePresetSize(PageSizePreset.a4).width;
    final text = _longDocument(40);
    final page = core.TypedPageOut(
      text: text,
      images: Uint32List(0),
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      stamp: 1,
    );
    final layout = TypedPageLayout.light(page, width);
    expect(layout.sheets.length, greaterThanOrEqualTo(2));
    for (final slice in layout.slices) {
      final sheet = layout.sheets[slice.sheet];
      final area = slice.area;
      expect(area.top, greaterThanOrEqualTo(sheet.top - 0.5));
      expect(area.bottom, lessThanOrEqualTo(sheet.bottom + 0.5));
    }

    final edited = text.replaceFirst('Wave notes', 'Wave note!');
    layout.update(
      edited,
      width: width,
      ink: BrandTokens.light.ink,
      paper: BrandTokens.light.desk,
      sheetColor: BrandTokens.light.sheetPlain,
      lineColor: documentLine,
      subtleInk: documentSubtleInk,
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
    );
    expect(layout.lastShapedBlocks, 1);
    expect(layout.lastPaginatedBlocks, lessThan(layout.blockCount));

    final rtlText = [
      for (var i = 1; i <= 45; i++)
        'فقرة $i: نقيس زمن عشر دورات متتالية بدقة حتى نجد **الدور** والتردد للموجة.',
    ].join('\n\n');
    final rtlLayout = TypedPageLayout.light(
      core.TypedPageOut(
        text: rtlText,
        images: Uint32List(0),
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        stamp: 2,
      ),
      width,
    );
    expect(rtlLayout.sheets.length, greaterThanOrEqualTo(2));
    expect(rtlLayout.slices.any((s) => s.block.fromRight), isTrue);
    for (final slice in rtlLayout.slices) {
      final sheet = rtlLayout.sheets[slice.sheet];
      expect(slice.area.top, greaterThanOrEqualTo(sheet.top - 0.5));
      expect(slice.area.bottom, lessThanOrEqualTo(sheet.bottom + 0.5));
    }

    final longParagraph = List.generate(38, (i) => 'Line group $i keeps sentences together cleanly across an exact A4 sheet boundary.').join(' ');
    final splitText = '${_longDocument(8)}\n\n$longParagraph';
    final splitLayout = TypedPageLayout.light(
      core.TypedPageOut(
        text: splitText,
        images: Uint32List(0),
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        stamp: 3,
      ),
      width,
    );
    expect(splitLayout.sheets.length, greaterThanOrEqualTo(2));
    final crossing = splitLayout.slices.where((s) => s.clipLocal != null && !s.marker).toList();
    expect(crossing.length, greaterThanOrEqualTo(2));
    final onFirst = crossing.firstWhere((s) => s.sheet == 0);
    final onSecond = crossing.firstWhere((s) => s.sheet == 1 && s.block == onFirst.block);
    expect(onFirst.lastLine + 1, onSecond.firstLine);
    expect(onFirst.area.bottom, lessThanOrEqualTo(splitLayout.sheets[0].bottom - typedPageSheetPadding.bottom + 1.0));
    expect(onSecond.area.top, greaterThanOrEqualTo(splitLayout.sheets[1].top + typedPageSheetPadding.top - 1.0));

    final p1 = splitLayout.sourceAt(onFirst.area.center);
    final p2 = splitLayout.sourceAt(onSecond.area.center);
    expect(p1, isNotNull);
    expect(p2, isNotNull);
    expect(p2!, greaterThan(p1!));
    splitLayout.dispose();
    rtlLayout.dispose();
    layout.dispose();
  });

  testWidgets('multi-sheet selection and picture paste while typing keep surrounding text intact', (tester) async {
    const channel = MethodChannel('ink_layer');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final png = await makePng(tester, 320, 180, BrandTokens.light.ink);
    final pasted = (await tester.runAsync(() => AddImages().takeForPage([ImageBytes(png)])))!;
    expect(pasted, hasLength(1));
    expect(pasted.single.$1, 'image');
    expect(pasted.single.$2, greaterThan(0));

    final tmp = Directory.systemTemp.createTempSync('canvelis_paste_typing_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final imgFile = File('${tmp.path}/clip.png')..writeAsBytesSync(png);
    core.newCanvas();
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        settings: const DeviceSettings(penPopupShown: true),
        pickImageFile: () async => imgFile.path,
      ),
    ));
    await frames(tester);

    final size = typedPagePresetSize(PageSizePreset.a4);
    final text = '${_longDocument(24)}\n\nTAIL_MARKER';
    final id = core.addTypedPage(
      name: 'Multi sheet',
      text: text,
      images: const [],
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      rect: [120, 80, size.width, 500],
    )!;
    core.floatEmbed(id: id);
    coreChanged(tester);
    await frames(tester);

    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('page-scroll-$id'))));
    await frames(tester);
    expect(field, findsOneWidget);
    final controller = tester.widget<TextField>(field).controller!;
    final start = controller.text.indexOf('Paragraph 2:');
    final end = controller.text.indexOf('TAIL_MARKER');
    expect(start, greaterThan(0));
    expect(end, greaterThan(start));
    controller.selection = TextSelection(baseOffset: start, extentOffset: end);
    const replacement = 'BRIDGED\n\n';
    tester.testTextInput.updateEditingValue(
      controller.value.replaced(controller.selection, replacement).copyWith(
        selection: TextSelection.collapsed(offset: start + replacement.length),
      ),
    );
    await frames(tester);
    await key(tester, LogicalKeyboardKey.escape);
    final afterCrossSheet = core.typedPage(id: id)!.text;
    expect(afterCrossSheet, contains('BRIDGED'));
    expect(afterCrossSheet, contains('TAIL_MARKER'));
    expect(afterCrossSheet, isNot(contains('Paragraph 2:')));

    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('page-scroll-$id'))));
    await frames(tester);
    final activeController = tester.widget<TextField>(field).controller!;
    final mid = activeController.text.indexOf('TAIL_MARKER');
    activeController.selection = TextSelection.collapsed(offset: mid);
    await openPill(tester, id);
    await tester.tap(find.byKey(ValueKey('page-picture-$id')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await frames(tester);
    expect(activeController.text, contains('![clip.png](asset:'));
    expect(activeController.text, contains('BRIDGED'));
    expect(activeController.text, contains('TAIL_MARKER'));
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.typedPage(id: id)!.images, isNotEmpty);
  });

  testWidgets('oversize inline image is constrained, missing image keeps words, and picture button inserts and prunes', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    final tmp = Directory.systemTemp.createTempSync('canvelis_page_img_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final png = await makePng(tester, 1600, 1200, BrandTokens.light.ink);
    final imgFile = File('${tmp.path}/wave.png')..writeAsBytesSync(png);

    core.newCanvas();
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        settings: const DeviceSettings(penPopupShown: true),
        pickImageFile: () async => imgFile.path,
      ),
    ));
    await frames(tester);

    final size = typedPagePresetSize(PageSizePreset.a4);
    final id = core.addTypedPage(
      name: 'Wave notes',
      text: 'Before\n![gone](asset:999)\n![rel](missing.png)\nAfter',
      images: const [999],
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      rect: [100, 80, size.width, size.height],
    )!;
    coreChanged(tester);
    await frames(tester);

    final missingLayout = TypedPageLayout.light(core.typedPage(id: id)!, size.width);
    expect(missingLayout.images.where((img) => img.missing), hasLength(2));
    expect(missingLayout.plain, contains('Before'));
    expect(missingLayout.plain, contains('After'));
    missingLayout.dispose();

    await openPill(tester, id);
    await tester.tap(find.byKey(ValueKey('page-picture-$id')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await frames(tester);

    final updated = core.typedPage(id: id)!;
    expect(updated.text, contains('![wave.png](asset:'));
    final realId = referencedAssetIds(updated.text).firstWhere((a) => a != 999);
    expect(updated.images, contains(realId));

    final withImage = TypedPageLayout.light(
      updated,
      size.width,
      imageInfo: (aid) {
        final info = core.imageAssetInfo(assetId: aid);
        return info == null ? null : (info.$1, info.$2);
      },
    );
    final placed = withImage.images.firstWhere((img) => img.assetId == realId);
    final maxW = size.width - 2 * typedPageTrayInset - typedPageSheetPadding.horizontal;
    expect(placed.rect.width, lessThanOrEqualTo(maxW + 0.5));
    expect(placed.rect.height / placed.rect.width, closeTo(1200 / 1600, 0.02));
    withImage.dispose();

    final beforeCount = core.typedPage(id: id)!.images.length;
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(160, 120));
    expect(field, findsOneWidget);
    final textField = tester.widget<TextField>(field);
    textField.controller!.selection = TextSelection(baseOffset: 0, extentOffset: textField.controller!.text.length);
    await type(tester, 'Cleaned');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.typedPage(id: id)!.images, isEmpty);
    expect(beforeCount, greaterThan(0));
    core.undo();
    expect(core.typedPage(id: id)!.images, contains(realId));
  });

  testWidgets('far-away page hides controls and thumbnail/PNG/PDF/SVG export include A4 page and image', (tester) async {
    await openCanvas(tester);
    final png = await makePng(tester, 400, 240, BrandTokens.light.ink);
    final assetId = await registerPng(tester, png);
    final size = typedPagePresetSize(PageSizePreset.a4);
    final text = '# Period\n\nTime one cycle from peak to peak.\n\n![wave](asset:$assetId)';
    final id = core.addTypedPage(
      name: 'Wave notes',
      text: text,
      images: [assetId],
      paperWidthMm: PageSizePreset.a4.shortMm,
      paperHeightMm: PageSizePreset.a4.longMm,
      rect: [100, 80, size.width, size.height],
    )!;
    coreChanged(tester);
    await frames(tester);

    expect(faceOf(id), findsOneWidget);
    core.zoomAt(x: 640, y: 400, factor: 120.0);
    coreChanged(tester);
    await frames(tester);
    expect(faceOf(id), findsOneWidget);
    core.zoomAt(x: 640, y: 400, factor: 41 / (120 * size.width));
    coreChanged(tester);
    await frames(tester);
    expect(tester.getSize(faceOf(id)).width, 40);
    core.zoomAt(x: 640, y: 400, factor: 39 / 41);
    coreChanged(tester);
    await frames(tester);
    expect(faceOf(id), findsNothing);
    expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing);

    final saved = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 4))))!;
    final preview = (await tester.runAsync(() => core.previewStrokes(bytes: saved, maxPoints: 10)))!;
    expect(preview.ok, isTrue);
    final pEmbed = preview.embeds.single;
    expect(pEmbed.page?.text, text);
    expect(pEmbed.pageImages, hasLength(1));

    final prevDir = Directory.systemTemp.createTempSync('canvelis_prev_');
    addTearDown(() => prevDir.deleteSync(recursive: true));
    final cnvlFile = File('${prevDir.path}/notes.cnvl')..writeAsBytesSync(saved);
    final thumb = (await tester.runAsync(() => PreviewCache(cacheDirectory: prevDir.path).getPreview(cnvlFile.path, title: 'Wave notes')))!;
    expect(thumb.status, PreviewStatus.ready);
    expect(thumb.pngBytes!.length, greaterThan(100));

    final handle = core.exportSnapshot(viewportW: 1280, viewportH: 800);
    final exporter = CanvasExport(snapshot: handle, pages: false, overlap: HighlighterOverlap.blend, screenPng: null);
    final pngBytes = (await tester.runAsync(() => exporter.bytes(const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas))))!;
    final pdfBytes = (await tester.runAsync(() => exporter.bytes(const ExportChoice(ExportFormat.pdf, ExportRange.wholeCanvas))))!;
    final svgBytes = (await tester.runAsync(() => exporter.bytes(const ExportChoice(ExportFormat.svg, ExportRange.wholeCanvas))))!;
    expect(pngBytes.length, greaterThan(100));
    expect(latin1.decode(pdfBytes), startsWith('%PDF-'));
    expect(pdfBytes.length, greaterThan(1000));
    final svgText = utf8.decode(svgBytes);
    expect(svgText, contains('aria-label="Period'));
    expect(svgText, contains('data:image/png;base64,'));
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('step3 screenshots at ${width.toInt()}px', (tester) async {
      final view = Size(width, 800);
      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      await openPageMenu(tester);
      await keep(tester, 'step3-menu-${width.toInt()}');
      await key(tester, LogicalKeyboardKey.escape);

      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      final png = await makePng(tester, 480, 260, BrandTokens.light.ink);
      final assetId = await registerPng(tester, png);
      final a4 = typedPagePresetSize(PageSizePreset.a4);
      final pageWidth = width < 500 ? 343.0 : math.min(a4.width, width - 120);
      final breakText = '${_longDocument(16)}\n\n![wave](asset:$assetId)\n\nAfter the picture.';
      final layout = TypedPageLayout.light(
        core.TypedPageOut(
          text: breakText,
          images: Uint32List.fromList([assetId]),
          paperWidthMm: PageSizePreset.a4.shortMm,
          paperHeightMm: PageSizePreset.a4.longMm,
          stamp: 1,
        ),
        pageWidth,
        imageInfo: (aid) => aid == assetId ? (480, 260) : null,
      );
      final breakId = core.addTypedPage(
        name: 'Wave notes',
        text: breakText,
        images: [assetId],
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        rect: [16, 80, pageWidth, layout.box.height],
      )!;
      layout.dispose();
      core.floatEmbed(id: breakId);
      coreChanged(tester);
      await frames(tester);
      final scroll = tester.widget<SingleChildScrollView>(find.byKey(ValueKey('page-scroll-$breakId'))).controller!;
      if (scroll.hasClients && scroll.position.maxScrollExtent > 0) {
        final fraction = width < 500 ? 0.72 : 0.55;
        scroll.jumpTo((scroll.position.maxScrollExtent * fraction).clamp(0.0, scroll.position.maxScrollExtent));
        await frames(tester);
      }
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await frames(tester);
      await keep(tester, 'step3-a4-break-${width.toInt()}');

      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      final imgAsset = await registerPng(tester, png);
      final imgPageW = width < 500 ? 343.0 : 520.0;
      final imgText = '# Period\n\nTime one cycle from peak to peak.\n\n![wave](asset:$imgAsset)\n\nThe period is T = 1/f.';
      final imgLayout = TypedPageLayout.light(
        core.TypedPageOut(
          text: imgText,
          images: Uint32List.fromList([imgAsset]),
          stamp: 1,
        ),
        imgPageW,
        imageInfo: (aid) => aid == imgAsset ? (480, 260) : null,
      );
      core.addTypedPage(
        name: 'Wave notes',
        text: imgText,
        images: [imgAsset],
        rect: [16, 100, imgPageW, imgLayout.box.height],
      );
      imgLayout.dispose();
      coreChanged(tester);
      await frames(tester);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await frames(tester);
      await keep(tester, 'step3-inline-image-${width.toInt()}');

      await openCanvas(tester, size: view, settings: const DeviceSettings(penPopupShown: true));
      final farAsset = await registerPng(tester, png);
      final farId = core.addTypedPage(
        name: 'Wave notes',
        text: imgText,
        images: [farAsset],
        paperWidthMm: PageSizePreset.a4.shortMm,
        paperHeightMm: PageSizePreset.a4.longMm,
        rect: [width / 2 - a4.width / 2, 400 - a4.height / 2, a4.width, a4.height],
      )!;
      expect(farId, greaterThan(0));
      coreChanged(tester);
      await frames(tester);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await frames(tester);
      core.zoomAt(x: width / 2, y: 400, factor: 108 / a4.width);
      coreChanged(tester);
      await frames(tester);
      await keep(tester, 'step3-far-preview-${width.toInt()}');
    });
  }
}
