import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart' show command;
import '../support/floating_embeds.dart' show settings;
import '../support/pump.dart';
import '../support/text_boxes.dart';

void main() {
  setUpAll(RustLib.init);
  setUpAll(loadTextFonts);

  testWidgets('floating double press places the caret on words and over either resize grip', (tester) async {
    await openCanvas(tester, settings: settings);
    const words = 'First line\nSecond line';
    final id = addText(words, width: 240, at: const Offset(500, 350));
    expect(core.floatEmbed(id: id), isTrue);
    coreChanged(tester);
    await frames(tester);
    final rect = tester.getRect(find.byKey(ValueKey('floating-picture-$id')));
    for (final (at, offset) in [
      (rect.topLeft + const Offset(6, 15), 0),
      (rect.bottomLeft + const Offset(6, -6), words.indexOf('Second')),
      (rect.bottomRight - const Offset(6, 6), words.length),
    ]) {
      await press(tester, at, times: 2);
      expect(field, findsOneWidget);
      expect(tester.widget<TextField>(field).controller!.selection, TextSelection.collapsed(offset: offset));
      await key(tester, LogicalKeyboardKey.escape);
    }
  });

  testWidgets('floating text follows image keys and stays out of the home picture and export', (tester) async {
    await openCanvas(tester, settings: settings);
    final id = addText('Read me', at: const Offset(500, 350), width: 200);
    core.setTool(tool: core.Tool.select);
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await frames(tester);
    await command(tester, 'Float on screen');
    await frames(tester);
    final body = find.byKey(ValueKey('floating-picture-$id'));
    final start = tester.getRect(body);
    await key(tester, LogicalKeyboardKey.arrowRight);
    await key(tester, LogicalKeyboardKey.bracketRight);
    expect(tester.getRect(body).left, closeTo(start.left + 1, .01));
    expect(tester.getRect(body).width, closeTo(start.width + 1, .01));
    await key(tester, LogicalKeyboardKey.enter);
    await tester.tap(find.byTooltip('Minimize'));
    await frames(tester);
    expect(body, findsNothing);
    await tester.tap(find.byTooltip('Restore ${listedText!.name}'));
    await frames(tester);
    await key(tester, LogicalKeyboardKey.keyD, control: true);
    final copy = core.listEmbeds().first.id;
    expect(copy, isNot(id));
    await key(tester, LogicalKeyboardKey.bracketLeft, control: true);
    expect(core.listEmbeds().last.id, copy);
    final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
    expect(bytes[4], 16);
    final preview = (await tester.runAsync(() => core.previewStrokes(bytes: bytes, maxPoints: 1000)))!;
    expect(preview.embeds, isEmpty);
    final geometry = (await tester.runAsync(() => core.exportGeometry(
        snapshot: core.exportSnapshot(viewportW: 1280, viewportH: 800), range: geo.ExportRange.wholeCanvas, unit: geo.ExportUnit.pt)))!;
    expect(geometry.pages.expand((page) => page.embeds), isEmpty);
    await tester.pumpWidget(const SizedBox());
    core.newCanvas();
    await tester.runAsync(() => core.openDocument(bytes: bytes));
    expect(core.listEmbeds().map((item) => item.id), [id, copy]);
    expect(core.textEmbed(id: copy)!.text, 'Read me');
  });

  testWidgets('the list floats text and the command pins the renamed box without a fill', (tester) async {
    await openCanvas(tester, settings: settings);
    final id = addText('Only the words', width: 250, at: const Offset(400, 400));
    coreChanged(tester);
    await frames(tester);
    await command(tester, 'Embeds');
    await tester.tap(find.byTooltip('Float on screen'));
    await frames(tester);
    expect(listedText!.floating, isTrue);
    await key(tester, LogicalKeyboardKey.escape);
    final title = find.byKey(ValueKey('embed-title-$id'));
    final start = tester.getCenter(title);
    const by = Offset(32, 45);
    await press(tester, start, to: start + by);
    expect(tester.getCenter(title), start + by);
    await tester.tapAt(start + by);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(start + by);
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('embed-name-field')), 'Plan');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await frames(tester);
    expect(listedText!.name, 'Plan');
    await press(tester, tester.getCenter(find.byKey(ValueKey('floating-picture-$id'))));
    await command(tester, 'Pin to canvas');
    await frames(tester);
    expect(listedText!.floating, isFalse);
    expect(core.textEmbed(id: id)!.text, 'Only the words');
    expect(core.textEmbed(id: id)!.background, isNull);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('floating text edits and pins where shown at $width', (tester) async {
      await openCanvas(tester, size: Size(width, 800), dark: true, settings: settings.copyWith(floatingPaletteVisible: false));
      final id = addText('River notes\nA quiet afternoon', width: 200, at: Offset(width / 2 - 100, 400));
      core.setTool(tool: core.Tool.select);
      core.selectEmbeds(ids: [id]);
      coreChanged(tester);
      await frames(tester);
      await tester.tap(find.byTooltip('Float on screen'));
      await frames(tester);
      final body = find.byKey(ValueKey('floating-picture-$id'));
      expect(body, findsOneWidget);
      expect(listedText!.floating, isTrue);
      expect(core.textEmbed(id: id)!.background, isNull);
      await keep(tester, 'floating-$width');
      await tester.tap(find.byTooltip('Text background'));
      await frames(tester);
      await keep(tester, 'dark-dots-$width');
      await tester.tap(find.byTooltip('Dark'));
      await frames(tester);
      final fill = core.textEmbed(id: id)!.background;
      expect(fill, isNotNull);
      await press(tester, tester.getCenter(body), times: 2);
      expect(field, findsOneWidget);
      await type(tester, 'After the rain');
      await key(tester, LogicalKeyboardKey.escape);
      expect(listedText!.floating, isTrue);
      expect(core.textEmbed(id: id)!.text, 'After the rain');
      expect(core.textEmbed(id: id)!.background, fill);
      final grip = find.byKey(ValueKey('floating-grip-$id'));
      await press(tester, tester.getCenter(grip), times: 2);
      final shown = tester.getRect(body);
      await tester.tap(find.byTooltip('Pin to canvas'));
      await frames(tester);
      expect(onlyText(tester).pictureRect, rectMoreOrLessEquals(shown, epsilon: .01));
      expect(core.textEmbed(id: id)!.background, fill);
    });
  }
}
