import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_bar.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'embed_floating_layer_test.dart' show addImage, desktop, floatImage, onLinux, openCanvas, pictureRect;
import 'support/pump.dart';

final _field = find.byKey(const ValueKey('embed-name-field'));

String _name() => core.listEmbeds().single.name;

core.EmbedFrame _pinned() =>
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero).pinned.single;

String _places() {
  final frame = core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
  return '${[for (final e in frame.pinned) (e.id, e.rect)]} ${[for (final e in frame.floatingEmbeds) (e.id, e.rect, e.state)]}';
}

Future<void> _addWeb(WidgetTester tester, {required bool pinned}) async {
  const at = [400.0, 250.0, 500.0, 300.0];
  final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: at)!;
  if (pinned) {
    final png = (await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes()))!;
    expect(core.pinWeb(id: id, shown: at, png: png), isTrue);
  }
  await _redraw(tester);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _redraw(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  coreChanged(tester);
  await _settle(tester);
}

Future<void> _openField(WidgetTester tester) async {
  final title = tester.getRect(find.byType(EmbedTitle)).centerLeft + const Offset(20, 0);
  await tester.tapAt(title);
  await tester.pump(const Duration(milliseconds: 100));
  await tester.tapAt(title);
  await tester.pump();
  expect(_field, findsOneWidget);
  expect(find.byTooltip('Pin to canvas'), findsNothing);
  final field = tester.widget<TextField>(_field);
  expect(field.focusNode!.hasFocus, isTrue);
  expect(field.controller!.selection, TextSelection(baseOffset: 0, extentOffset: _name().length));
}

Future<void> _enter(WidgetTester tester) async {
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  for (final floating in [false, true]) {
    testWidgets('drag the ${floating ? 'floating' : 'pinned'} image title with mouse, finger and pen', (tester) => onLinux(() async {
      await openCanvas(tester);
      await (floating ? floatImage : addImage)(tester, zoom: 6);
      final title = find.byType(EmbedTitle);
      for (final kind in [ui.PointerDeviceKind.mouse, ui.PointerDeviceKind.touch, ui.PointerDeviceKind.stylus]) {
        final start = tester.getRect(title).centerLeft + const Offset(20, 0);
        const by = Offset(60, 30);
        await tester.dragFrom(start, by, kind: kind);
        await _settle(tester);
        expect(tester.getRect(title).centerLeft + const Offset(20, 0), start + by, reason: kind.name);
      }
    }));
  }

  final kinds = <String, Future<void> Function(WidgetTester)>{
    'a pinned picture': (tester) => addImage(tester, zoom: 6),
    'a floating picture': (tester) => floatImage(tester, zoom: 6),
    'a pinned website': (tester) => _addWeb(tester, pinned: true),
    'a floating website': (tester) => _addWeb(tester, pinned: false),
  };
  for (final MapEntry(key: kind, value: add) in kinds.entries) {
    testWidgets('$kind shows its name and a double press renames it in place', (tester) => onLinux(() async {
      await openCanvas(tester);
      await add(tester);
      final old = _name();
      expect(find.descendant(of: find.byType(EmbedTitle), matching: find.text(old)), findsOneWidget);

      await _openField(tester);
      await tester.enterText(_field, 'Plan');
      await _enter(tester);
      expect(_field, findsNothing);
      expect(_name(), 'Plan');
      expect(find.text('Plan'), findsOneWidget);
      core.undo();
      expect(_name(), old, reason: 'one undo step');
      core.redo();
      expect(_name(), 'Plan');

      await _openField(tester);
      final before = _places();
      for (final key in [LogicalKeyboardKey.delete, LogicalKeyboardKey.backspace, LogicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.space, LogicalKeyboardKey.keyE]) {
        await tester.sendKeyEvent(key);
      }
      await tester.pump();
      expect(_places(), before, reason: 'keys go to the name, not to the canvas');
      await tester.enterText(_field, 'Never');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(_field, findsNothing);
      expect(_name(), 'Plan');

      await _openField(tester);
      await tester.enterText(_field, '   ');
      await _enter(tester);
      expect(_name(), 'Plan');

      await _openField(tester);
      await tester.enterText(_field, 'Left');
      core.setTool(tool: core.Tool.select);
      await tester.tapAt(const Offset(1200, 820));
      await tester.pump(const Duration(milliseconds: 400));
      expect(_field, findsNothing);
      expect(_name(), 'Left');
      core.undo();
      expect(_name(), 'Plan', reason: 'neither Escape nor an empty name left a step');
    }));
  }

  testWidgets('Rename in the menus of floating and pinned embeds asks for the name, and the list shows it',
      (tester) => onLinux(() async {
    await openCanvas(tester);
    final id = await floatImage(tester);
    final center = pictureRect(tester, id).center;
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(center);
    await tester.pump();
    await tester.tap(find.byTooltip('Rename'));
    await _settle(tester);
    await tester.enterText(_field, 'Floating plan');
    await tester.tap(find.widgetWithText(FilledButton, 'Rename'));
    await _settle(tester);
    expect(_name(), 'Floating plan');

    expect(core.pinEmbed(id: id, shown: [500, 300, 300, 200]), isTrue);
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await tester.pump();
    await tester.tap(find.byTooltip('Rename'));
    await _settle(tester);
    await tester.enterText(_field, 'Pinned plan');
    await _enter(tester);
    await _settle(tester);
    expect(_name(), 'Pinned plan');

    await tester.tap(find.byTooltip('More options'));
    await _settle(tester);
    await tester.tap(find.text('Embeds').last);
    await _settle(tester);
    expect(find.descendant(of: find.byKey(ValueKey('embed-list-row-$id')), matching: find.text('Pinned plan')), findsOneWidget);
  }));

  testWidgets('a pinned picture gains its strip above itself, and loses it when it is small', (tester) => onLinux(() async {
    await openCanvas(tester);
    await addImage(tester, zoom: 1);
    final world = _pinned().pictureRect;
    final center = desktop.center(Offset.zero);
    for (final (factor, shown) in [(6.0, true), (0.5, true), (0.2, false), (1 / 0.6, false)]) {
      core.zoomAt(x: center.dx, y: center.dy, factor: factor);
      await _redraw(tester);
      final picture = _pinned().pictureRect;
      expect(find.byType(EmbedTitle), shown ? findsOneWidget : findsNothing, reason: '${picture.width} wide');
      if (!shown) continue;
      final strip = tester.getRect(find.byType(EmbedBar));
      expect(strip.bottomLeft, offsetMoreOrLessEquals(picture.topLeft, epsilon: 0.01));
      expect(strip.width, moreOrLessEquals(picture.width, epsilon: 0.01));
      expect(strip.height, moreOrLessEquals(embedBarHeight * picture.width / 340, epsilon: 0.01));
    }
    expect(_pinned().pictureRect.width, moreOrLessEquals(world.width, epsilon: 0.01));
    expect(_pinned().pictureRect.topLeft, offsetMoreOrLessEquals(world.topLeft, epsilon: 0.01));
  }));
}
