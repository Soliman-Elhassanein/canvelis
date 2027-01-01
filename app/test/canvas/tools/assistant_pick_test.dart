import 'dart:ui' as ui;

import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/screens/canvas_shortcuts.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/floating_embeds.dart' show settings;
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

void main() {
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  late GlobalKey panel;
  final images = <Uint8List>[];
  final names = <int, String>{};
  var finished = 0;
  BuildContext screen(WidgetTester tester) => tester.element(find.byType(CanvasShortcuts));
  bool pick(WidgetTester tester) => CanvasScreen.pick(
    screen(tester),
    AssistantPick(
      panelKey: panel,
      selected: () => names.keys.toSet(),
      add: (id, name) => names[id] = name,
      crop: images.add,
      done: () => finished++,
    ),
  );
  Future<void> start(WidgetTester tester, {double width = 1280, double ratio = 1}) async {
    images.clear();
    names.clear();
    finished = 0;
    panel = GlobalKey();
    await openCanvas(tester, size: Size(width, 800), ratio: ratio, settings: settings);
    final entry = OverlayEntry(
      builder: (_) => Positioned(
        left: 180,
        top: 390,
        width: 80,
        height: 100,
        child: Material(
          key: panel,
          color: Colors.red,
          child: AssistantPickTrigger(
            child: TextButton(onPressed: () => pick(tester), child: const Text('Pick')),
          ),
        ),
      ),
    );
    Overlay.of(screen(tester)).insert(entry);
    await frames(tester);
  }

  testWidgets('Pick leaves an unfinished text edit alone', (tester) async {
    await start(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await tester.tap(find.byKey(const ValueKey('text-choice-box')));
    await frames(tester);
    await press(tester, const Offset(290, 180));
    await type(tester, 'Draft');
    await tester.tap(find.text('Pick'));
    await frames(tester);
    expect(find.byType(AssistantPickSurface), findsNothing);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(pick(tester), isFalse);
    await frames(tester);
    expect(tester.widget<TextField>(field).controller!.text, 'Draft');
    expect(core.listEmbeds(), isEmpty);
  });

  testWidgets('rename and Undo invalidate both a captured source and a pending tap', (tester) async {
    await start(tester);
    final id = addText('Original words', at: const Offset(130, 180));
    coreChanged(tester);
    await frames(tester);
    expect(pick(tester), isTrue);
    await frames(tester);
    final capture = tester.widget<AssistantPanel>(find.byType(AssistantPanel)).capture!;
    final name = core.listEmbeds().single.name;
    final source = capture(id, name);
    expect(source.current, isTrue);
    final tap = await tester.startGesture(const Offset(160, 196));
    expect(core.renameEmbed(id: id, name: 'Changed'), isTrue);
    core.undo();
    expect(core.listEmbeds().single.name, name);
    await tap.up();
    expect(names, isEmpty);
    expect(source.current, isFalse);
    expect(capture(id, name).current, isTrue);
  });

  testWidgets('same-name objects stay distinct, picking leaves history and subsequent drawing intact', (tester) async {
    await start(tester);
    final a = addText('Matching title', at: const Offset(130, 180));
    final b = addText('Matching title', at: const Offset(130, 280));
    coreChanged(tester);
    await frames(tester);
    final before = core.debugSessionStats();
    expect(pick(tester), isTrue);
    await frames(tester);
    await press(tester, const Offset(160, 196));
    await press(tester, const Offset(160, 296), kind: ui.PointerDeviceKind.touch);
    expect(names.keys, [a, b]);
    expect(names.values.every((s) => s.isNotEmpty), isTrue);
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    await key(tester, LogicalKeyboardKey.escape);
    expect(finished, 1);
    expect(core.debugSessionStats().undoLen, before.undoLen);
    await press(tester, const Offset(380, 420), to: const Offset(480, 470));
    expect(core.debugSessionStats().strokeCount, before.strokeCount + BigInt.one);
  });

  testWidgets('two Visuals named Pulse retain their own local identity', (tester) async {
    await start(tester);
    final ids = <int>[];
    for (final x in [340.0, 740.0]) {
      final id = core.addVisualDraft(rect: [x, 220, 360, 240]);
      expect(core.setVisualCode(id: id, code: '<!doctype html><html><body>Pulse</body></html>'), isTrue);
      expect(core.renameEmbed(id: id, name: 'Pulse'), isTrue);
      if (ids.isNotEmpty) expect(core.floatEmbed(id: id), isTrue);
      ids.add(id);
    }
    coreChanged(tester);
    await frames(tester);
    await tester.tap(find.text('Pick'));
    await frames(tester);
    expect(find.byType(AssistantPickSurface), findsOneWidget);
    for (final id in ids) {
      final rect = id == ids.first
          ? const Rect.fromLTWH(340, 220, 360, 240)
          : tester.getRect(find.byKey(ValueKey('floating-embed-$id')));
      await press(tester, rect.center);
    }
    expect(names, {for (final id in ids) id: 'Pulse'});
    await keep(tester, 'pulse');
    await tester.binding.handlePopRoute();
    await frames(tester);
    expect(finished, 1);
    expect(names, hasLength(2));
  });

  testWidgets('a covering PDF gives fading guidance without the PDF or the underlying note', (tester) async {
    await start(tester);
    addText('Behind', at: const Offset(130, 180));
    const rect = [100.0, 120.0, 300.0, 240.0];
    final id = core.addPdf(name: 'Book', original: false, link: 'missing.pdf', pages: [(0, 12)], rect: rect)!;
    expect(core.pinEmbed(id: id, shown: rect), isTrue);
    coreChanged(tester);
    await frames(tester);
    expect(pick(tester), isTrue);
    await frames(tester);
    await press(tester, const Offset(160, 196));
    final hint = find.text('Drag to capture an area, or select text inside the PDF.');
    expect(hint, findsOneWidget);
    await frames(tester, 40);
    expect(hint, findsNothing);
    await press(tester, const Offset(115, 150), to: const Offset(325, 220));
    await settle(tester);
    expect(names, isEmpty);
    expect(images, isEmpty);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('interior occlusion, explicit touch crop and exact reviewed pixels at $width', (tester) async {
      const ratio = 1.5;
      await start(tester, width: width, ratio: ratio);
      final shift = width > 600 ? 300.0 : 0.0;
      await press(tester, Offset(240 + shift, 218), to: Offset(116 + shift, 231), kind: ui.PointerDeviceKind.stylus);
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      expect(pick(tester), isTrue);
      await frames(tester);
      await keep(tester, 'picker-$width');
      await press(tester, const Offset(70, 310), to: const Offset(340, 560));
      expect(find.text('Choose an unobstructed area of visible handwriting.'), findsOneWidget);
      await frames(tester, 30);
      await settle(tester);
      expect(images, isEmpty);
      await tester.tap(find.text('Crop'));
      await frames(tester);
      final original = await look(tester, ratio: ratio);
      await press(
        tester,
        Offset(240.4 + shift, 290.4),
        to: Offset(70.4 + shift, 190.4),
        kind: ui.PointerDeviceKind.touch,
      );
      await settle(tester);
      expect(images, hasLength(1));
      await tester.runAsync(() async {
        final codec = await ui.instantiateImageCodec(images.single);
        final crop = (await codec.getNextFrame()).image;
        expect(crop.width, 254);
        expect(crop.height, 149);
        final bytes = (await crop.toByteData())!.buffer.asUint8List();
        final full = (await original.toByteData())!.buffer.asUint8List();
        for (var y = 0; y < crop.height; y++) {
          final offset = ((286 + y) * original.width + 106 + (shift * ratio).round()) * 4;
          expect(bytes.sublist(y * 1016, (y + 1) * 1016), full.sublist(offset, offset + 1016));
        }
        expect(bytes.toSet().length, greaterThan(2));
        crop.dispose();
        original.dispose();
        codec.dispose();
      });
      await tester.tap(find.text('Done'));
      await frames(tester);
      expect(finished, 1);
    });
  }

  testWidgets('an opaque pointer-transparent overlay blocks canvas capture', (tester) async {
    await start(tester);
    expect(pick(tester), isTrue);
    final cover = OverlayEntry(
      builder: (_) => const Positioned(
        left: 500,
        top: 250,
        width: 50,
        height: 50,
        child: IgnorePointer(child: ColoredBox(color: Colors.red)),
      ),
    );
    Overlay.of(screen(tester)).insert(cover);
    await frames(tester);
    await press(tester, const Offset(450, 200), to: const Offset(600, 350));
    await settle(tester);
    expect(images, isEmpty);
    expect(find.text('Choose an unobstructed area of visible handwriting.'), findsOneWidget);
  });

  for (final covered in [true, false]) {
    testWidgets('crop samples the painted drag before the next frame, covered $covered', (tester) async {
      await start(tester);
      expect(pick(tester), isTrue);
      final cover = OverlayEntry(
        builder: (_) => const Positioned(
          left: 500,
          top: 250,
          width: 50,
          height: 50,
          child: IgnorePointer(child: ColoredBox(color: Colors.red)),
        ),
      );
      final overlay = Overlay.of(screen(tester));
      if (covered) overlay.insert(cover);
      await frames(tester);
      final gesture = await tester.startGesture(const Offset(450, 200), kind: ui.PointerDeviceKind.mouse);
      await gesture.moveTo(const Offset(600, 350));
      await tester.pump();
      await gesture.up();
      if (covered) cover.remove();
      await tester.pump();
      await settle(tester);
      expect(images, hasLength(covered ? 0 : 1));
      if (covered) {
        expect(find.text('Choose an unobstructed area of visible handwriting.'), findsOneWidget);
      }
    });
  }

  for (final initiallyCovered in [true, false]) {
    testWidgets('crop rejects changing coverage during readback, initially covered $initiallyCovered', (tester) async {
      await start(tester);
      expect(pick(tester), isTrue);
      final cover = OverlayEntry(
        builder: (_) => const Positioned(
          left: 500,
          top: 250,
          width: 50,
          height: 50,
          child: IgnorePointer(child: ColoredBox(color: Colors.red)),
        ),
      );
      final overlay = Overlay.of(screen(tester));
      if (initiallyCovered) overlay.insert(cover);
      await frames(tester);
      final gesture = await tester.startGesture(const Offset(450, 200), kind: ui.PointerDeviceKind.mouse);
      await gesture.moveTo(const Offset(600, 350));
      await gesture.up();
      await tester.pump();
      if (initiallyCovered) {
        cover.remove();
      } else {
        overlay.insert(cover);
      }
      await tester.pump();
      await settle(tester);
      expect(images, isEmpty);
      expect(find.text('Choose an unobstructed area of visible handwriting.'), findsOneWidget);
    });
  }

  testWidgets('floating note blocks the interior, touch swipes only pan and secondary contacts cancel', (tester) async {
    await start(tester);
    final id = addText('Private', at: const Offset(540, 370), width: 150);
    expect(core.floatEmbed(id: id), isTrue);
    coreChanged(tester);
    await frames(tester);
    final card = find.byKey(ValueKey('floating-picture-$id'));
    final rect = tester.getRect(card);
    final before = core.debugSessionStats();
    expect(pick(tester), isTrue);
    await frames(tester);
    await press(tester, rect.topLeft - const Offset(30, 30), to: rect.bottomRight + const Offset(30, 30));
    await settle(tester);
    expect(images, isEmpty);
    expect(find.text('Choose an unobstructed area of visible handwriting.'), findsOneWidget);
    await frames(tester, 30);
    await press(tester, rect.center, to: rect.center + const Offset(80, 20), kind: ui.PointerDeviceKind.touch);
    await frames(tester);
    expect(names, isEmpty);
    expect(images, isEmpty);
    expect(tester.getRect(card), rect);
    final one = await tester.startGesture(rect.center);
    final two = await tester.startGesture(const Offset(350, 300));
    await two.up();
    await one.up();
    expect(names, isEmpty);
    await press(tester, rect.center);
    expect(names.keys, [id]);
    expect(core.debugSessionStats().undoLen, before.undoLen);
  });

  testWidgets('swipe pans instead of attaching and pointer drags preserve Redo', (tester) async {
    await start(tester);
    addText('Visible', at: const Offset(540, 240), width: 150);
    coreChanged(tester);
    await frames(tester);
    await press(tester, const Offset(450, 410), to: const Offset(600, 490));
    core.undo();
    coreChanged(tester);
    await frames(tester);
    final saved = core.debugSessionStats();
    expect(saved.redoLen, BigInt.one);
    final top = onlyText(tester).rect[1];
    expect(pick(tester), isTrue);
    await frames(tester);
    await press(tester, const Offset(720, 310), to: const Offset(720, 420), kind: ui.PointerDeviceKind.touch);
    expect(onlyText(tester).rect[1], greaterThan(top));
    expect(images, isEmpty);
    for (final kind in [ui.PointerDeviceKind.stylus, ui.PointerDeviceKind.mouse]) {
      await press(tester, const Offset(750, 450), to: const Offset(870, 540), kind: kind);
      await settle(tester);
    }
    expect(images, hasLength(2));
    expect(core.debugSessionStats().redoLen, saved.redoLen);
    expect(core.debugSessionStats().undoLen, saved.undoLen);
    expect(core.debugSessionStats().strokeCount, saved.strokeCount);
  });

  testWidgets('a held floating object cannot be taken over by Pick', (tester) async {
    await start(tester);
    final id = addText('Held', at: const Offset(480, 300));
    expect(core.floatEmbed(id: id), isTrue);
    coreChanged(tester);
    await frames(tester);
    final at = tester.getCenter(find.byKey(ValueKey('floating-picture-$id')));
    final drag = await tester.startGesture(at, kind: ui.PointerDeviceKind.mouse);
    expect(pick(tester), isFalse);
    await drag.cancel();
    await frames(tester);
    expect(pick(tester), isTrue);
  });

  testWidgets('pointer cancel, stale geometry and late encoding cannot attach', (tester) async {
    await start(tester);
    expect(pick(tester), isTrue);
    await frames(tester);
    for (final action in ['cancel', 'stale', 'late']) {
      final drag = await tester.startGesture(const Offset(120, 180), kind: ui.PointerDeviceKind.mouse);
      await drag.moveTo(const Offset(300, 280));
      if (action == 'cancel') {
        await drag.cancel();
      } else {
        if (action == 'stale') coreChanged(tester);
        await drag.up();
        if (action == 'late') CanvasScreen.cancelPick(screen(tester));
      }
      await settle(tester);
      expect(images, isEmpty);
      if (finished > 0 && action != 'late') {
        expect(pick(tester), isTrue);
        await frames(tester);
      }
    }
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
  });

  bool samePaint(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var changed = 0;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i] && ++changed > a.length ~/ 100) return false;
    }
    return true;
  }

  Future<Uint8List> paint(WidgetTester tester, Rect area) async {
    final image = await look(tester);
    final data = (await tester.runAsync(() => image.toByteData()))!;
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final rows = <int>[];
    final left = area.left.round() * 4;
    final width = area.width.round() * 4;
    for (var y = area.top.round(); y < area.bottom.round(); y++) {
      final row = y * image.width * 4 + left;
      rows.addAll(bytes.sublist(row, row + width));
    }
    image.dispose();
    return Uint8List.fromList(rows);
  }

  testWidgets('Pick keeps pinned text and ink painted without a flash', (tester) async {
    await start(tester);
    final id = addText('Stable words', at: const Offset(560, 220), width: 200);
    await press(tester, const Offset(300, 560), to: const Offset(420, 620));
    coreChanged(tester);
    await frames(tester);
    final embed = onlyText(tester).rect;
    final text = Rect.fromLTWH(embed[0], embed[1], embed[2], embed[3]);
    final ink = const Rect.fromLTWH(280, 540, 180, 100);
    final textBefore = await paint(tester, text);
    final inkBefore = await paint(tester, ink);
    expect(pick(tester), isTrue);
    await frames(tester);
    expect(find.byType(AssistantPickSurface), findsOneWidget);
    expect(find.byKey(const ValueKey('pinned-layer')), findsOneWidget);
    expect(find.byKey(ValueKey(id)), findsOneWidget);
    expect(samePaint(await paint(tester, text), textBefore), isTrue);
    expect(samePaint(await paint(tester, ink), inkBefore), isTrue);
    await press(tester, text.center, to: text.bottomRight + const Offset(40, 20));
    await settle(tester);
    expect(images, isEmpty);
    expect(find.text('Choose an unobstructed area of visible handwriting.'), findsOneWidget);
    expect(samePaint(await paint(tester, text), textBefore), isTrue);
    CanvasScreen.cancelPick(screen(tester));
    await frames(tester);
    expect(find.byType(AssistantPickSurface), findsNothing);
    expect(samePaint(await paint(tester, text), textBefore), isTrue);
  });

  testWidgets('Pick keeps a pinned Visual mounted at its place', (tester) async {
    await start(tester);
    final id = core.addVisualDraft(rect: [400, 240, 360, 240]);
    expect(core.setVisualCode(id: id, code: '<!doctype html><html><body>Pulse</body></html>'), isTrue);
    expect(core.renameEmbed(id: id, name: 'Pulse'), isTrue);
    coreChanged(tester);
    await frames(tester);
    const rect = Rect.fromLTWH(400, 240, 360, 240);
    final before = await paint(tester, rect);
    expect(pick(tester), isTrue);
    await frames(tester);
    expect(find.byType(AssistantPickSurface), findsOneWidget);
    expect(find.byKey(const ValueKey('pinned-layer')), findsOneWidget);
    expect(await paint(tester, rect), before);
    CanvasScreen.cancelPick(screen(tester));
    await frames(tester);
    expect(find.byType(AssistantPickSurface), findsNothing);
    expect(await paint(tester, rect), before);
  });
}
