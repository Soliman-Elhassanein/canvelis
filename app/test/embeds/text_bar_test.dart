import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart' show command;
import '../support/pump.dart';
import '../support/text_boxes.dart';

void main() {
  setUpAll(RustLib.init);
  setUpAll(loadTextFonts);

  for (final width in [375.0, 820.0, 1280.0]) {
    for (final dark in [false, true]) {
      testWidgets('text title renames and moves at $width dark=$dark', (tester) async {
        final size = Size(width, 800);
        await openCanvas(tester, size: size, dark: dark);
        await key(tester, LogicalKeyboardKey.keyT);
        await press(tester, size.center(Offset.zero) - const Offset(90, 0));
        const words = 'Notes for today';
        await type(tester, words);
        await key(tester, LogicalKeyboardKey.escape);
        await key(tester, LogicalKeyboardKey.escape);
        final box = onlyText(tester);
        final title = find.byType(EmbedTitle);
        expect(find.text('Text ${box.id}'), findsOneWidget);
        expect(tester.getRect(title).bottom, closeTo(box.pictureRect.top, .01));
        await keep(tester, 'text-$width-${dark ? 'dark' : 'light'}');
        final start = tester.getCenter(title);
        const by = Offset(24, 60);
        await press(tester, start, to: start + by);
        expect(onlyText(tester).pictureRect.topLeft, box.pictureRect.topLeft + by);
        await key(tester, LogicalKeyboardKey.keyZ, control: true);
        expect(onlyText(tester).pictureRect, box.pictureRect);
        await tester.tapAt(start, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tapAt(start, kind: PointerDeviceKind.mouse);
        await tester.pump();
        await tester.enterText(find.byKey(const ValueKey('embed-name-field')), 'Plan');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await frames(tester);
        expect(listedText!.name, 'Plan');
        expect(core.textEmbed(id: box.id)!.text, words);
        core.undo();
        expect(listedText!.name, box.name);
      });
    }
  }

  testWidgets('a one-line title stays full size then follows the shown line height', (tester) async {
    await openCanvas(tester);
    final id = addText('Notes for today', at: const Offset(320, 300));
    var zoom = 1.0;
    for (final next in [1.0, .91, .90, .25, .1]) {
      core.zoomAt(x: 320, y: 300, factor: next / zoom);
      zoom = next;
      coreChanged(tester);
      await frames(tester);
      final title = tester.getRect(find.byKey(ValueKey('pinned-bar-$id')));
      expect(title.height, closeTo((2 * 27 * next).clamp(0.0, 49.0), .01));
    }
  });

  testWidgets('editing a short box keeps its title still and leaves the space beside it free', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    const at = Offset(420, 400);
    await press(tester, at);
    await type(tester, 'Hi');
    await key(tester, LogicalKeyboardKey.escape);
    await key(tester, LogicalKeyboardKey.escape);
    final title = find.byKey(ValueKey('pinned-bar-${onlyText(tester).id}'));
    final before = tester.getRect(title);
    expect(before.width, closeTo(onlyText(tester).pictureRect.width, .01));
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, at);
    await type(tester, 'A longer line of text');
    expect(tester.getRect(title), before);
    await key(tester, LogicalKeyboardKey.escape);
    await key(tester, LogicalKeyboardKey.escape);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, tester.getRect(title).centerRight + const Offset(5, 0));
    expect(field, findsOneWidget);
    await type(tester, 'Another');
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds(), hasLength(2));
  });

  testWidgets('text crosses ink via the menu, keys, command bar and list', (tester) async {
    await openCanvas(tester);
    core.setTool(tool: core.Tool.draw);
    core.pointerDown(id: BigInt.one, x: 320, y: 320, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 520, y: 320, tUs: BigInt.from(10000));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(20000));
    final id = addText('Text over ink', at: const Offset(300, 300));
    core.setTool(tool: core.Tool.select);
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await frames(tester);
    void check(bool top) {
      final room = core.layerRoom(id: id);
      expect((room.above, room.below), (!top, top));
    }
    check(true);
    await tester.tap(find.byTooltip('Layer: move up or down'));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('layer-down')));
    await frames(tester);
    check(false);
    await key(tester, LogicalKeyboardKey.escape);
    await key(tester, LogicalKeyboardKey.bracketRight, control: true);
    check(true);
    await command(tester, 'Move to bottom');
    check(false);
    await command(tester, 'Embeds');
    await tester.tap(find.byTooltip('Layer of ${listedText!.name}'));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('layer-top')));
    await frames(tester);
    check(true);
  });
}
