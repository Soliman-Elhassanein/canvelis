import 'package:canvelis/canvas/render/text_marks.dart';
import 'package:canvelis/embeds/text_typing.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  const at = Offset(180, 370);
  const words = 'مرحبا **بالعالم**\n- قائمة';
  late String clip;
  late int reads;

  setUp(() {
    clip = words;
    reads = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.hasStrings') return {'value': clip.isNotEmpty};
        if (call.method == 'Clipboard.getData') {
          reads++;
          return {'text': clip};
        }
        return null;
      },
    );
  });

  testWidgets('keyboard paste centers a box and undo removes it', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    final box = onlyText(tester);
    expect(box.rect[0], 640);
    expect(core.textEmbed(id: box.id)!.text, words);
    expect(startsFromRight(words), isTrue);
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(core.listEmbeds(), isEmpty);
  });

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
    testWidgets('Select drags pasted text with $kind', (tester) async {
      await openCanvas(tester);
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      final box = onlyText(tester);
      final start = Offset(box.rect[0] + 45, box.rect[1] + 24);
      await press(tester, start, to: start + const Offset(100, 60), kind: kind);
      final moved = onlyText(tester);
      expect(moved.id, box.id);
      expect(moved.rect[0], closeTo(box.rect[0] + 100, 1));
      expect(moved.rect[1], closeTo(box.rect[1] + 60, 1));
    });
  }

  testWidgets('Command V uses the pointer position', (tester) async {
    await openCanvas(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(at);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await key(tester, LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await mouse.removePointer();
    expect(onlyText(tester).rect[0], at.dx);
  });

  testWidgets('oversized paste adds nothing', (tester) async {
    await openCanvas(tester);
    clip = 'x' * (mostTypedLetters + 1);
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(find.textContaining('text box is full'), findsOneWidget);
    expect(core.listEmbeds(), isEmpty);
    expect(core.canUndo(), isFalse);
  });

  testWidgets('typing uses the selection and then the caret', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, at);
    await type(tester, 'a word!');
    final controller = tester.widget<TextField>(field).controller!;
    controller.selection = const TextSelection(baseOffset: 2, extentOffset: 6);
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(controller.text, 'a $words!');
    clip = '?';
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(controller.text, 'a $words?!');
    clip = 'x' * mostTypedLetters;
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(controller.text, 'a $words?!');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds(), hasLength(1));
  });

  testWidgets('holding in the editor pastes into that box', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, at);
    await type(tester, 'word');
    await tester.longPressAt(tester.getTopLeft(field) + const Offset(18, 12));
    await frames(tester);
    await tester.tap(find.text('Paste'));
    await frames(tester);
    expect(tester.widget<TextField>(field).controller!.text, contains(words));
    expect(core.listEmbeds(), isEmpty);
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds(), hasLength(1));
  });

  for (final width in [375, 820, 1280]) {
    for (final dark in [false, true]) {
      final name = '$width-${dark ? "dark" : "light"}';
      testWidgets('a hold on selected text keeps the selection $name', (tester) async {
        await openCanvas(tester, size: Size(width.toDouble(), 800), dark: dark);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(const Offset(74, 470));
        await key(tester, LogicalKeyboardKey.keyV, control: true);
        await mouse.removePointer();
        final box = onlyText(tester);
        final finger = await tester.startGesture(Offset(box.rect[0] + 10, box.rect[1] + 10));
        await frames(tester, 7);
        expect(find.text('Paste'), findsNothing);
        await finger.up();
        await frames(tester);
        expect(core.selectionCount(), 1);
        await key(tester, LogicalKeyboardKey.escape);
        expect(core.selectionCount(), 0);
        await keep(tester, '$name-text');
      });

      testWidgets('finger paste at the press $name', (tester) async {
        await openCanvas(tester, size: Size(width.toDouble(), 800), dark: dark);
        final finger = await tester.startGesture(at);
        await frames(tester, 7);
        expect(find.text('Paste'), findsOneWidget);
        expect(reads, 0);
        await finger.up();
        await frames(tester);
        expect(core.canUndo(), isFalse);
        await keep(tester, '$name-menu');
        await tester.tap(find.text('Paste'));
        await frames(tester);
        final box = onlyText(tester);
        expect(box.rect[0], at.dx);
        expect(core.textEmbed(id: box.id)!.text, words);
        await keep(tester, '$name-box');
        core.undo();
        expect(core.canUndo(), isFalse);
      });
    }
  }

  testWidgets('every tool offers Paste without leaving a mark', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    for (final tool in ['Pen', 'Highlighter', 'Eraser', 'Shapes', 'Select', 'Hand', 'Text']) {
      if (tool != 'Pen') await tester.tap(find.byTooltip(tool));
      await frames(tester);
      final finger = await tester.startGesture(at);
      await frames(tester, 7);
      expect(find.text('Paste'), findsOneWidget, reason: tool);
      await finger.up();
      await tester.tapAt(const Offset(900, 400));
      await frames(tester);
      expect(field, findsNothing);
      expect(core.canUndo(), isFalse, reason: tool);
    }
  });

  testWidgets('whole stroke eraser hold restores ink before showing Paste', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(eraserMode: EraserMode.stroke, penPopupShown: true));
    await press(tester, at - const Offset(60, 0), to: at + const Offset(60, 0));
    await key(tester, LogicalKeyboardKey.keyE);
    final finger = await tester.startGesture(at);
    await frames(tester, 7);
    expect(find.text('Paste'), findsOneWidget);
    await finger.up();
    await tester.tapAt(const Offset(900, 400));
    await frames(tester);
    core.undo();
    expect(core.canUndo(), isFalse);
  });

  testWidgets('movement, another finger, a pen or an empty clipboard prevent a menu', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    for (final action in ['move', 'pinch', 'empty', 'pen']) {
      clip = action == 'empty' ? '' : words;
      final first = await tester.startGesture(
        at,
        kind: action == 'pen' ? PointerDeviceKind.stylus : PointerDeviceKind.touch,
      );
      await tester.pump();
      if (action == 'move') await first.moveBy(const Offset(20, 0));
      final second = ['pinch', 'pen'].contains(action) ? await tester.startGesture(at * 2) : null;
      await frames(tester, 8);
      expect(find.text('Paste'), findsNothing, reason: action);
      await second?.up();
      await first.up();
      await frames(tester);
    }
  });
}
