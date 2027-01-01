import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/map_canvas.dart' show mapEditor, mapTopic;
import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';

const _settings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'});
const _sizes = [
  (Size(375, 740), PointerDeviceKind.touch),
  (Size(820, 1100), PointerDeviceKind.stylus),
  (Size(1280, 800), PointerDeviceKind.mouse),
];
const _words = 'River notes that wrap onto a second line';
final _ring = find.byKey(const ValueKey('pinned-ring'));
final _menu = find.byType(MenuItemButton);

core.EmbedFrame _card(Size size, int id) =>
    RustEngine().frame(size.width, size.height, 0).pinned.singleWhere((card) => card.id == id);

Iterable<int> get _ids => core.listEmbeds().map((embed) => embed.id);

int _editMap(Size size, int id, core.MapEditIn edit) {
  final revision = RustEngine().frame(size.width, size.height, 0).assistantRevision!;
  return core.editMindMap(turn: core.beginMindMapEdit(id: id, revision: revision)!, edits: [edit], images: [])!;
}

core.MindMapOut _map(Size size, int id) =>
    core.mindMap(id: id, revision: RustEngine().frame(size.width, size.height, 0).assistantRevision!)!;

enum _Surface {
  map('mind map', 234, ['Rename Journey', 'More'], ['Layer', 'Clone', 'Ask AI', 'Cut', 'Copy', 'Delete']),
  text('text box', 268, ['Rename Text 1', 'Show Markdown', 'Float on screen', 'More'],
      ['Layer', 'Clone', 'Convert to page', 'Cut', 'Copy', 'Delete']);

  const _Surface(this.noun, this.pillWidth, this.buttons, this.actions);
  final String noun;
  final double pillWidth;
  final List<String> buttons;
  final List<String> actions;

  Finder get editor => this == map ? mapEditor : field;

  int add(Size size, Offset center) {
    if (this == text) return addText(_words, at: center - const Offset(90, 30), width: 180);
    final revision = RustEngine().frame(size.width, size.height, 0).assistantRevision!;
    final id = core.addMindMap(revision: revision, name: 'Journey', at: (center.dx, center.dy - 60))!;
    _editMap(size, id, const core.MapEditIn(kind: core.MapEditKind.layout, layout: core.MapLayout.vertical));
    _editMap(size, id, const core.MapEditIn(kind: core.MapEditKind.heading, topic: 1, text: 'Journey'));
    final child = _editMap(size, id,
        const core.MapEditIn(kind: core.MapEditKind.insert, parent: 1, index: 0, side: core.BranchSide.right));
    _editMap(size, id, core.MapEditIn(kind: core.MapEditKind.heading, topic: child, text: 'Tickets'));
    return id;
  }

  Offset spot(Size size, int id) {
    final card = _card(size, id);
    if (this == text) return card.pictureRect.center;
    final map = _map(size, id);
    final (left, top, width, height) = map.topics.first.rect;
    return card.pictureRect.topLeft +
        Offset(left - map.bounds.$1 + width / 2, top - map.bounds.$2 + height / 2) * card.pageZoom;
  }

  String words(Size size, int id) => this == map ? _map(size, id).topics.first.heading : core.textEmbed(id: id)!.text;

  Future<void> open(WidgetTester tester, Size size, int id) async {
    await press(tester, spot(size, id), kind: PointerDeviceKind.touch);
    if (this == map) {
      expect((gripOf(id).evaluate().length, _ring.evaluate().length, mapTopic.evaluate().length), (1, 0, 1));
      await tester.tap(gripOf(id));
      await frames(tester);
    }
    expect((gripOf(id).evaluate().length, _ring.evaluate().length, core.selectionCount()), (1, 1, 1));
  }

  Future<void> edit(WidgetTester tester, Size size, int id) async {
    await press(tester, spot(size, id), times: 2);
    await settle(tester);
    expect(tester.widget<TextField>(editor).focusNode!.hasFocus, isTrue);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  Future<void> start(WidgetTester tester, Size size, {bool dark = false, bool blank = true}) =>
      openCanvas(tester, size: size, dark: dark, blank: blank, settings: _settings);

  Future<void> shown(WidgetTester tester) async {
    coreChanged(tester);
    await settle(tester);
  }

  Future<int> place(WidgetTester tester, _Surface surface, Size size, {double zoom = 1, Offset? at}) async {
    final center = at ?? Offset(size.width / 2, 400);
    final id = surface.add(size, center);
    if (zoom != 1) core.zoomAt(x: center.dx, y: center.dy, factor: zoom);
    await key(tester, LogicalKeyboardKey.keyS);
    await shown(tester);
    return id;
  }

  Finder corner(int id, EmbedCorner corner) =>
      find.byKey(ValueKey('pinned-${corner == EmbedCorner.lowerLeft ? 'scale' : 'resize'}-$id'));

  Future<void> history(WidgetTester tester, {bool redo = false}) async {
    if (redo) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    if (redo) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await settle(tester);
  }

  Future<Uint8List> pixels(WidgetTester tester, Rect area) async {
    final image = await look(tester);
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawImage(image, -area.topLeft, Paint());
    final picture = recorder.endRecording();
    return (await tester.runAsync(() async {
      final crop = await picture.toImage(area.width.round(), area.height.round());
      final bytes = (await crop.toByteData())!.buffer.asUint8List();
      crop.dispose();
      picture.dispose();
      image.dispose();
      return bytes;
    }))!;
  }

  for (final surface in _Surface.values) {
    for (final (size, pointer) in _sizes) {
      for (final dark in [false, true]) {
        testWidgets('${surface.name} frame, actions and labels at ${size.width} dark=$dark', (tester) async {
          final semantics = tester.ensureSemantics();
          await start(tester, size, dark: dark);
          final id = await place(tester, surface, size);
          expect(pillOf(id).evaluate().length, surface == _Surface.map ? 0 : 1);
          await surface.open(tester, size, id);
          final name = '${surface.name}-${size.width.toInt()}-${dark ? 'dark' : 'light'}';
          Rect verify() {
            final box = _card(size, id).pictureRect;
            final face = tester.getRect(faceOf(id));
            expect(tester.getRect(_ring), rectMoreOrLessEquals(box, epsilon: 1e-6));
            expect(tester.getCenter(corner(id, EmbedCorner.lowerLeft)), offsetMoreOrLessEquals(box.bottomLeft, epsilon: 1e-6));
            expect(tester.getCenter(corner(id, EmbedCorner.lowerRight)), offsetMoreOrLessEquals(box.bottomRight, epsilon: 1e-6));
            final center = surface == _Surface.text && size.width == 375 ? 179.0 : box.center.dx;
            final place = Rect.fromLTWH(center - surface.pillWidth / 2, box.top - 43, surface.pillWidth, 38);
            expect(face, rectMoreOrLessEquals(place, epsilon: 1e-6));
            expect(find.descendant(of: pillOf(id), matching: find.byType(Tooltip)).evaluate().map(
                (element) => (element.widget as Tooltip).message), surface.buttons);
            return box;
          }

          final box = verify();
          await keep(tester, name);
          final proportional = surface == _Surface.map;
          expect(find.semantics.byLabel('Resize ${surface.noun}, keeping its shape'), findsExactly(proportional ? 2 : 1));
          expect(find.semantics.byLabel('Resize ${surface.noun}'), findsExactly(proportional ? 0 : 1));
          expect(find.semantics.byLabel(RegExp('^Hide actions for ')), findsOne);

          await openSettings(tester, id);
          expect(tester.widgetList<MenuItemButton>(_menu).map((item) => (item.child! as Text).data), surface.actions);
          expect(find.bySemanticsLabel('Delete 1 ${surface.noun}'), findsOneWidget);
          expect(find.byTooltip('Minimize to Embeds').evaluate().length, proportional ? 0 : 1);
          await keep(tester, '$name-menu');
          await key(tester, LogicalKeyboardKey.escape);
          expect(_menu, findsNothing);

          if (gripOf(id).evaluate().isEmpty) await surface.open(tester, size, id);
          tester.platformDispatcher.textScaleFactorTestValue = 2;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await frames(tester);
          expect(verify(), box);
          await keep(tester, '$name-large');
          tester.semantics.increase(find.semantics.byLabel('Resize ${surface.noun}, keeping its shape').first);
          await frames(tester);
          final larger = verify();
          expect(larger.longestSide, closeTo(box.longestSide + 1, 1e-6));
          expect(larger.width / larger.height, closeTo(box.width / box.height, 1e-6));
          semantics.dispose();
        });
      }

      for (final zoom in [.6, 1.0, 1.2]) {
        testWidgets('${surface.name} corners follow a ${pointer.name} at ${size.width} zoom $zoom', (tester) async {
          await start(tester, size);
          final id = await place(tester, surface, size, zoom: zoom, at: Offset(size.width / 2 - 35, 400));
          for (final side in EmbedCorner.values) {
            final before = _card(size, id);
            final from = before.pictureRect;
            final content = surface.words(size, id);
            final left = side == EmbedCorner.lowerLeft;
            final by = Offset(left ? -24 : 24, 12);
            if (gripOf(id).evaluate().isEmpty) await surface.open(tester, size, id);
            void verify(core.EmbedFrame after) {
              final to = after.pictureRect;
              expect(to.width, greaterThan(from.width));
              expect(surface.words(size, id), content);
              if (surface == _Surface.text && !left) {
                expect(after.pageZoom, closeTo(before.pageZoom, 1e-9));
                expect(after.pageWidth, closeTo(before.pageWidth + 24 / zoom, 1e-9));
                final layout = TextBoxLayout(content, color: Colors.black, size: 20, width: after.pageWidth);
                expect(to.height, closeTo(layout.box.height * zoom, .01));
                layout.dispose();
              } else {
                expect(after.pageWidth, closeTo(before.pageWidth, 1e-9));
                expect(to.width / to.height, closeTo(from.width / from.height, 1e-6));
                expect((left ? to.topRight - from.topRight : to.topLeft - from.topLeft).distance, lessThan(.01));
              }
            }

            final start = tester.getCenter(corner(id, side));
            final cancelled = await tester.startGesture(start, kind: pointer);
            await cancelled.moveBy(by);
            await tester.pump();
            verify(_card(size, id));
            await cancelled.cancel();
            await frames(tester);
            expect(_card(size, id).pictureRect, rectMoreOrLessEquals(from, epsilon: 1e-9));

            await press(tester, start, to: start + by, kind: pointer);
            final after = _card(size, id);
            final to = after.pictureRect;
            expect(tester.getRect(_ring), rectMoreOrLessEquals(to, epsilon: 1e-6));
            verify(after);
            await history(tester);
            expect(_card(size, id).pictureRect, rectMoreOrLessEquals(from, epsilon: 1e-9));
            await history(tester, redo: true);
            expect(_card(size, id).pictureRect, rectMoreOrLessEquals(to, epsilon: 1e-9));
            await history(tester);
          }
        });
      }

      testWidgets('${surface.name} keeps its draft, caret and place through updates at ${size.width}', (tester) async {
        await start(tester, size);
        final id = await place(tester, surface, size);
        await surface.edit(tester, size, id);
        await type(tester, 'Morning walk');
        final controller = tester.widget<TextField>(surface.editor).controller!;
        controller.selection = const TextSelection(baseOffset: 2, extentOffset: 7);
        await settle(tester);
        final box = tester.getRect(surface.editor);
        void kept() {
          final now = tester.widget<TextField>(surface.editor);
          expect(now.controller, same(controller));
          expect((controller.text, controller.selection),
              ('Morning walk', const TextSelection(baseOffset: 2, extentOffset: 7)));
          expect(now.focusNode!.hasFocus, isTrue);
        }

        await start(tester, size, dark: true, blank: false);
        kept();
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await settle(tester);
        kept();
        expect(tester.getCenter(surface.editor), offsetMoreOrLessEquals(box.center, epsilon: .01));
        final before = _card(size, id).pictureRect;
        final pan = await tester.createGesture(kind: PointerDeviceKind.trackpad);
        await pan.panZoomStart(Offset(size.width / 2, 560));
        await pan.panZoomUpdate(Offset(size.width / 2, 560), pan: const Offset(14, -22));
        await pan.panZoomEnd();
        await settle(tester);
        final moved = _card(size, id).pictureRect.topLeft - before.topLeft;
        expect(moved.distance, greaterThan(20));
        if (surface == _Surface.map) {
          expect((mapEditor.evaluate().length, mapTopic.evaluate().length), (0, 0));
        } else {
          kept();
          expect(tester.getCenter(field), offsetMoreOrLessEquals(box.center + moved, epsilon: .01));
          await key(tester, LogicalKeyboardKey.escape);
          expect(field, findsNothing);
        }
        expect(surface.words(size, id), 'Morning walk');
      });

      testWidgets('${surface.name} moves, copies and goes once per action at ${size.width}', (tester) async {
        await start(tester, size);
        final id = await place(tester, surface, size);
        final from = _card(size, id).pictureRect;
        final words = surface.words(size, id);
        const by = Offset(25, 60);
        await surface.open(tester, size, id);
        for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
          final grip = tester.getCenter(gripOf(id));
          final cancelled = await tester.startGesture(grip, kind: kind);
          await cancelled.moveBy(by);
          await tester.pump();
          expect(_card(size, id).pictureRect.topLeft, offsetMoreOrLessEquals(from.topLeft + by, epsilon: 1e-9));
          await cancelled.cancel();
          await frames(tester);
          expect(_card(size, id).pictureRect, from);
          await press(tester, grip, to: grip + by, kind: kind);
          expect(_card(size, id).pictureRect, rectMoreOrLessEquals(from.shift(by), epsilon: 1e-9));
          await history(tester);
          expect(_card(size, id).pictureRect, from);
          if (gripOf(id).evaluate().isEmpty) await surface.open(tester, size, id);
        }
        Focus.of(tester.element(find.descendant(of: gripOf(id), matching: find.byType(Icon))), createDependency: false)
            .requestFocus();
        await frames(tester);
        await key(tester, LogicalKeyboardKey.enter);
        expect((gripOf(id).evaluate().length, core.selectionCount()), (0, 0));

        await surface.open(tester, size, id);
        await pillAction(tester, id, 'Clone');
        await settle(tester);
        final copy = _ids.singleWhere((other) => other != id);
        expect((_ids.length, surface.words(size, copy)), (2, words));
        await history(tester);
        expect(_ids, [id]);
        await key(tester, LogicalKeyboardKey.escape);
        await surface.open(tester, size, id);
        await key(tester, LogicalKeyboardKey.delete);
        expect(_ids, isEmpty);
        expect((gripOf(id).evaluate().length, _ring.evaluate().length), (0, 0));
        await history(tester);
        expect((_ids.single, surface.words(size, id), _card(size, id).pictureRect), (id, words, from));
        await key(tester, LogicalKeyboardKey.escape);
        await surface.open(tester, size, id);
        await pillAction(tester, id, 'Delete');
        expect(_ids, isEmpty);
        await history(tester);
        expect((_ids.single, surface.words(size, id), _card(size, id).pictureRect), (id, words, from));
      });
    }

    testWidgets('${surface.name} leaves no editor, pill or focus behind and reopens as saved', (tester) async {
      const size = Size(820, 1100);
      await start(tester, size);
      final id = await place(tester, surface, size);
      await surface.edit(tester, size, id);
      await type(tester, 'Morning walk');
      await key(tester, LogicalKeyboardKey.escape);
      final card = _card(size, id);
      final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
      await surface.edit(tester, size, id);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
      expect(FocusManager.instance.primaryFocus, isA<FocusScopeNode>());

      await start(tester, size);
      expect((surface.editor.evaluate().length, pillOf(id).evaluate().length, _ring.evaluate().length), (0, 0, 0));
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() => core.openDocument(bytes: bytes));
      await start(tester, size, blank: false);
      await settle(tester);
      expect((surface.words(size, id), _card(size, id).pictureRect, core.canUndo()), ('Morning walk', card.pictureRect, false));
      await key(tester, LogicalKeyboardKey.keyS);
      await surface.open(tester, size, id);
      await tester.pumpWidget(const SizedBox());
      core.newCanvas();
      await start(tester, size);
      expect((pillOf(id).evaluate().length, _ring.evaluate().length, _menu.evaluate().length), (0, 0, 0));
    });
  }

  for (final (size, _) in _sizes) {
    testWidgets('text and map edits undo, redo and redraw one at a time at ${size.width}', (tester) async {
      await start(tester, size);
      final map = await place(tester, _Surface.map, size, at: Offset(size.width / 2 - 72, 300));
      final text = await place(tester, _Surface.text, size, at: Offset(size.width / 2 - 72, 520));
      core.zoomAt(x: size.width / 2, y: 400, factor: .8);
      await shown(tester);
      const area = Rect.fromLTRB(4, 120, 230, 570);
      final shift = Offset(size.width / 2 - 187.5, 0);
      Future<(String, String, Uint8List)> state() async {
        for (var i = 0; i < 3; i++) {
          await key(tester, LogicalKeyboardKey.escape);
        }
        await tester.sendEventToBinding(TestPointer(9, PointerDeviceKind.mouse).hover(Offset(size.width / 2, 620)));
        await settle(tester);
        expect((mapTopic.evaluate().length, _ring.evaluate().length), (0, 0));
        return (_Surface.map.words(size, map), _Surface.text.words(size, text), await pixels(tester, area.shift(shift)));
      }

      void same((String, String, Uint8List) now, (String, String, Uint8List) then) {
        expect((now.$1, now.$2), (then.$1, then.$2));
        expect(listEquals(now.$3, then.$3), isTrue, reason: 'the picture of ${then.$1} and ${then.$2}');
      }

      final first = await state();
      await _Surface.text.edit(tester, size, text);
      final typed = tester.widget<TextField>(field).controller!;
      await frames(tester, 10);
      await type(tester, 'Morning');
      await frames(tester, 10);
      await type(tester, 'Morning walk');
      await frames(tester, 10);
      await key(tester, LogicalKeyboardKey.keyZ, control: true);
      expect((typed.text, _Surface.text.words(size, text)), ('Morning', _words));
      await tester.tap(find.byTooltip('Redo'));
      await frames(tester);
      expect((typed.text, _Surface.text.words(size, text)), ('Morning walk', _words));
      final second = await state();
      expect((second.$1, second.$2), ('Journey', 'Morning walk'));
      expect(listEquals(first.$3, second.$3), isFalse);

      await _Surface.map.edit(tester, size, map);
      await type(tester, 'Voyage');
      final third = await state();
      expect((third.$1, third.$2), ('Voyage', 'Morning walk'));
      expect(listEquals(second.$3, third.$3), isFalse);

      await press(tester, _Surface.map.spot(size, map));
      expect(mapTopic, findsOneWidget);
      await history(tester);
      same(await state(), second);
      await press(tester, _Surface.text.spot(size, text));
      await history(tester);
      same(await state(), first);
      await history(tester, redo: true);
      same(await state(), second);
      await press(tester, _Surface.map.spot(size, map));
      await history(tester, redo: true);
      same(await state(), third);
      expect(core.canRedo(), isFalse);
    });

    testWidgets('a press reaches the upper of two overlapping surfaces at ${size.width}', (tester) async {
      await start(tester, size);
      final at = Offset(size.width / 2, 400);
      final map = await place(tester, _Surface.map, size, at: at);
      final text = await place(tester, _Surface.text, size, at: at - const Offset(0, 60));
      final spot = _Surface.map.spot(size, map);
      expect(_card(size, text).pictureRect.contains(spot), isTrue);
      await press(tester, spot, kind: PointerDeviceKind.touch);
      expect((gripOf(text).evaluate().length, mapTopic.evaluate().length), (1, 0));
      await key(tester, LogicalKeyboardKey.bracketLeft, control: true);
      await key(tester, LogicalKeyboardKey.escape);
      await press(tester, spot, kind: PointerDeviceKind.touch);
      expect((gripOf(text).evaluate().length, gripOf(map).evaluate().length, mapTopic.evaluate().length), (0, 1, 1));
      await history(tester);
      await key(tester, LogicalKeyboardKey.escape);
      await press(tester, spot, kind: PointerDeviceKind.touch);
      expect((gripOf(text).evaluate().length, mapTopic.evaluate().length), (1, 0));
    });
  }

  testWidgets('a text draft stays out of a document that replaces its own', (tester) async {
    const size = Size(820, 1100);
    Future<void> show(String path) async {
      await tester.pumpWidget(MaterialApp(home: CanvasScreen(inkLayer: false, canvasPath: path, settings: _settings)));
      await settle(tester);
    }

    await start(tester, size);
    await show('first');
    final id = await place(tester, _Surface.text, size);
    await _Surface.text.edit(tester, size, id);
    await type(tester, 'Morning walk');
    core.newCanvas();
    await show('second');
    await press(tester, const Offset(600, 800));
    expect((field.evaluate().length, _ring.evaluate().length, _ids.length, core.canUndo()), (0, 0, 0, false));
  });

  testWidgets('a canvas saved before the shared frame opens, edits and saves again without loss', (tester) async {
    const size = Size(820, 1100);
    final bytes = File('test/fixtures/map_and_text.cnvl').readAsBytesSync();
    final canvasId = List.filled(16, 1);
    Future<void> reopen(Uint8List bytes) async {
      await tester.pumpWidget(const SizedBox());
      core.newCanvas();
      expect(await tester.runAsync(() => core.openDocument(bytes: bytes)), canvasId);
      await start(tester, size, blank: false);
      await key(tester, LogicalKeyboardKey.keyS);
      await settle(tester);
    }

    void verify({String river = '# River\nSome **bold** notes', String journey = 'Journey'}) {
      expect(core.listEmbeds().map((embed) => (embed.id, embed.name, embed.floating)),
          [(3, 'Text 3', true), (2, 'Text 2', false), (1, 'Journey', false)]);
      expect(_card(size, 1).pictureRect, const Rect.fromLTWH(177, 184, 506, 232));
      expect(_card(size, 2).pictureRect.topLeft, const Offset(200, 600));
      expect((_card(size, 2).pageWidth, core.textEmbed(id: 2)!.background), (240, 0xFFFDE68A));
      expect([for (final id in [2, 3]) core.textEmbed(id: id)!.text], [river, 'Floating words']);
      expect(_map(size, 1).topics.map((topic) => (topic.heading, topic.collapsed, topic.childCount, topic.rect)), [
        (journey, false, 2, (0.0, 0.0, 198.0, 74.0)),
        ('Tickets', true, 1, (300.0, -55.0, 158.0, 56.0)),
        ('Food', false, 0, (300.0, 73.0, 158.0, 56.0)),
      ]);
    }

    await reopen(bytes);
    verify();
    expect(find.byKey(const ValueKey('floating-picture-3')), findsOneWidget);
    expect((await tester.runAsync(() => core.saveDocument(canvasId: canvasId)))!, bytes);
    await _Surface.text.edit(tester, size, 2);
    await type(tester, '# River\nMore notes');
    await key(tester, LogicalKeyboardKey.escape);
    await key(tester, LogicalKeyboardKey.escape);
    await _Surface.map.edit(tester, size, 1);
    await type(tester, 'Voyage');
    await key(tester, LogicalKeyboardKey.escape);
    await reopen((await tester.runAsync(() => core.saveDocument(canvasId: canvasId)))!);
    verify(river: '# River\nMore notes', journey: 'Voyage');
    _editMap(size, 1, const core.MapEditIn(kind: core.MapEditKind.collapse, topic: 2, collapsed: false));
    expect(_map(size, 1).topics.map((topic) => topic.heading), ['Voyage', 'Tickets', 'Food', 'Trains']);
  });
}
