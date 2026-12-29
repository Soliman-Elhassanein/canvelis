import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/floating_layer.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/zoom_label.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/floating_embeds.dart' show addImage, openCanvas, pictureRect, settings;
import '../support/pdf_windows.dart' as pdf;
import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart' show addText;

Finder pill(int id) => find.byKey(ValueKey('embed-pill-$id'));
Finder grip(int id) => find.byKey(ValueKey('embed-grip-$id'));
final corners = find.byType(EmbedCornerMark);

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 260));
  await tester.pump();
}

Future<void> press(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await settle(tester);
}

core.EmbedFrame card(int id) =>
    core.frame(width: 1440, height: 900, frameIntervalUs: BigInt.zero).pinned.singleWhere((e) => e.id == id);

Future<int> image(WidgetTester tester, {bool floating = false, double x = 550}) async {
  final id = await addImage(tester, zoom: 1);
  expect(core.resizePinnedEmbed(id: id, rect: [x, 300, 240, 160], width: 240, commit: true), isTrue);
  if (floating) expect(core.floatEmbed(id: id), isTrue);
  coreChanged(tester);
  await settle(tester);
  return id;
}

Future<void> checkSizes(WidgetTester tester, int id, {bool recorder = false}) async {
  Size? openSize;
  for (final factor in [0.4, 2.5, 1.25]) {
    core.zoomAt(x: 530, y: 300, factor: factor);
    coreChanged(tester);
    await settle(tester);
    expect(tester.getSize(faceOf(id)), recorder ? const Size(23, 3) : const Size(40, 5));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(pill(id)));
    await settle(tester);
    expect(tester.getSize(faceOf(id)), const Size(49, 6));
    await mouse.removePointer();
    await press(tester, pill(id));
    openSize ??= tester.getSize(faceOf(id));
    expect(tester.getSize(faceOf(id)), Size(openSize.width, 38));
    expect(tester.getSize(grip(id)), const Size(36, 38));
    for (final mark in tester.widgetList<EmbedCornerMark>(corners)) {
      expect(tester.getSize(find.byWidget(mark)), const Size.square(48));
    }
    await press(tester, grip(id));
    expect(corners, findsNothing);
  }
}

void main() {
  pdf.setUpPdfWindows();

  void checkPin(WidgetTester tester, int id, {required bool floating}) {
    final button = find.ancestor(
      of: pillButton(id, floating ? 'Pin to canvas' : 'Float on screen'),
      matching: find.byType(IconButton),
    );
    final style = tester.widget<IconButton>(button).style!;
    for (final state in [WidgetState.hovered, WidgetState.focused, WidgetState.pressed]) {
      final states = {state, if (!floating) WidgetState.selected};
      final fill = style.backgroundColor!.resolve(states);
      expect(fill, floating ? Colors.transparent : isNot(Colors.transparent));
      if (floating) expect(style.overlayColor!.resolve(states), Colors.transparent);
    }
  }

  Future<void> checkClipboard(WidgetTester tester, int id) async {
    await openSettings(tester, id);
    expect(find.textContaining('stays in Embeds'), findsNothing);
    await tester.tap(find.widgetWithText(MenuItemButton, 'Copy'));
    await settlePill(tester);
    expect(core.listEmbeds().single.id, id);
    expect(core.canPaste(), isTrue);
    await openSettings(tester, id);
    await tester.tap(find.widgetWithText(MenuItemButton, 'Cut'));
    await settlePill(tester);
    expect(core.listEmbeds(), isEmpty);
    expect(core.canPaste(), isTrue);
  }

  for (final floating in [false, true]) {
    testWidgets('More matches the image toolbar and actions, floating $floating', (tester) async {
      await openCanvas(tester);
      final id = await image(tester, floating: floating);
      await openSettings(tester, id);
      final items = tester.widgetList<MenuItemButton>(find.byType(MenuItemButton));
      expect(items.map((item) => (item.child as Text).data), [
        'Layer', 'Clone', 'Cut', 'Copy', 'Delete',
      ]);
      final layer = tester.getRect(find.widgetWithText(MenuItemButton, 'Layer'));
      final bar = tester.getRect(faceOf(id));
      expect(layer.right, closeTo(bar.right - 6, 1));
      expect(layer.top, closeTo(bar.bottom + 12, 1));
      expect(layer.size, const Size(200, 32));
      expect(tester.getSize(find.byTooltip('Minimize to Embeds')), const Size(34, 32));
    });
  }

  for (final size in const [Size(375, 812), Size(820, 1180), Size(1440, 900)]) {
    testWidgets('recorder pill matches the image offset and drags at ${size.width}', (tester) async {
      await openCanvas(tester, size: size, deviceSettings: settings.copyWith(floatingPaletteVisible: false));
      final picture = await image(tester, x: size.width / 2 - 120);
      final frame = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
      final offset = tester.getCenter(faceOf(picture)) - frame.pinned.single.pictureRect.topCenter;
      final id = core.addRecorder()!;
      coreChanged(tester);
      await settle(tester);
      final recorder = find.byKey(ValueKey('pinned-recorder-$id'));
      final before = tester.getRect(recorder);
      expect(tester.getCenter(faceOf(id)) - before.topCenter, offset);
      const by = Offset(0, 64);
      await tester.dragFrom(tester.getCenter(faceOf(id)), by, kind: PointerDeviceKind.mouse);
      await settle(tester);
      expect(tester.getRect(recorder), before.shift(by));
      expect(grip(id), findsNothing);
    });
  }

  testWidgets('recorder pill clears the palette when only the top of the hit area overlaps', (tester) async {
    await openCanvas(tester, size: const Size(375, 812));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await settle(tester);
    final palette = tester.widget<EmbedPill>(find.byType(EmbedPill)).palette!;
    final box = tester.getRect(find.byKey(ValueKey('pinned-recorder-$id')));
    final centered = Rect.fromCenter(center: box.topCenter.translate(0, -24), width: 64, height: 48);
    expect(palette.overlaps(centered), isTrue);
    expect(palette.bottom, lessThan(centered.center.dy));
    final target = tester.getRect(pill(id));
    expect(target.size, centered.size);
    expect(target.overlaps(palette), isFalse);
    expect(pill(id).hitTestable(), findsOneWidget);
  });

  for (final width in [375.0, 820.0]) {
    testWidgets('floating clipboard controls fit at $width', (tester) async {
      final size = Size(width, 812);
      await openCanvas(tester, size: size);
      final id = await image(tester, floating: true, x: 36);
      await openSettings(tester, id);
      for (final action in ['Cut', 'Copy', 'Delete']) {
        final rect = tester.getRect(find.widgetWithText(MenuItemButton, action));
        expect(rect.intersect(Offset.zero & size), rect);
      }
      await tester.tap(find.widgetWithText(MenuItemButton, 'Copy'));
      await settlePill(tester);
      expect(core.canPaste(), isTrue);
    });
  }

  testWidgets('pills leave the minimap geometry and saved canvas unchanged', (tester) async {
    await openCanvas(tester);
    final id = await image(tester);
    final other = await image(tester, x: 900);
    final first = card(id).pictureRect;
    final second = card(other).pictureRect;
    core.MinimapSnapshot map() => core.minimapUpdate(aspect: 1.6, knownInkRev: BigInt.zero).snapshot!;
    final before = map();
    await openPill(tester, id);
    final after = map();
    expect(after.strokes.map((stroke) => stroke.points), before.strokes.map((stroke) => stroke.points));
    expect(after.strokes.map((stroke) => stroke.color), before.strokes.map((stroke) => stroke.color));
    expect(after.pins, before.pins);
    expect(after.pageRects, before.pageRects);
    expect(after.strokes.map((stroke) => stroke.widthNorm), before.strokes.map((stroke) => stroke.widthNorm));
    core.selectEmbeds(ids: [id, other]);
    coreChanged(tester);
    await settle(tester);
    expect(core.selectionCount(), 2);
    expect(grip(id), findsNothing);
    final bytes = await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1)));
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.runAsync(() => core.openDocument(bytes: bytes!));
    expect(card(id).pictureRect, first);
    expect(card(other).pictureRect, second);
    expect(core.listEmbeds().length, 2);
  });

  for (final floating in [false, true]) {
    for (final kind in ['picture', if (!floating) 'recorder', 'text', 'page', 'website', 'visual', 'prompt']) {
      testWidgets('$kind opens just its own two handles, floating $floating', (tester) async {
        await openCanvas(tester);
        const rect = [390.0, 210.0, 440.0, 360.0];
        final id = switch (kind) {
          'picture' => await image(tester, floating: floating),
          'recorder' => core.addRecorder()!,
          'text' => addText('A note on the canvas\nSecond line', at: const Offset(390, 210)),
          'page' => core.addTypedPage(name: 'Page', text: 'Paragraph', images: const [], rect: rect)!,
          'website' => core.addWeb(name: 'Site', address: 'https://example.org/', rect: rect)!,
          _ => core.addVisual(name: 'Sketch', code: kind == 'prompt' ? '' : 'test', rect: rect),
        };
        if (kind == 'text' || kind == 'page') {
          if (floating) expect(core.floatEmbed(id: id), isTrue);
        } else if (!floating && kind == 'website') {
          final png = await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes());
          expect(core.pinWeb(id: id, shown: rect, png: png!), isTrue);
        } else if (!floating && kind != 'picture' && kind != 'recorder') {
          expect(core.pinEmbed(id: id, shown: rect), isTrue);
        }
        coreChanged(tester);
        await settle(tester);
        expect(find.byType(EmbedTitle), findsNothing);
        await press(tester, pill(id));
        expect(grip(id), findsOneWidget);
        expect(corners, findsNWidgets(2));
        if (kind != 'recorder') checkPin(tester, id, floating: floating);
        await press(tester, grip(id));
        expect(corners, findsNothing);
        await checkSizes(tester, id, recorder: kind == 'recorder');
        await checkClipboard(tester, id);
        await pdf.close(tester);
      });
    }

    testWidgets('tap opens one picture, grip, canvas and Escape close it, floating $floating', (tester) async {
      await openCanvas(tester);
      final id = await image(tester, floating: floating);
      final other = await image(tester, floating: !floating, x: 940);
      expect(find.byType(EmbedTitle), findsNothing);
      expect(corners, findsNothing);
      expect(tester.getSize(pill(id)).height, greaterThanOrEqualTo(44));
      for (final how in ['grip', 'canvas', 'Escape', 'another pill']) {
        await press(tester, pill(id));
        expect(grip(id), findsOneWidget);
        expect(corners, findsNWidgets(2));
        switch (how) {
          case 'grip': await tester.tap(grip(id));
          case 'canvas': await tester.tapAt(const Offset(350, 520));
          case 'Escape': await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          case 'another pill': await tester.tap(pill(other));
        }
        await settle(tester);
        expect(grip(id), findsNothing, reason: how);
        expect(corners, findsNWidgets(how == 'another pill' ? 2 : 0), reason: how);
      }
      expect(grip(other), findsOneWidget);
    });

    testWidgets('dragging a closed pill moves without opening and one tap renames, floating $floating', (tester) async {
      await openCanvas(tester);
      final id = await image(tester, floating: floating);
      Rect rect() => floating ? pictureRect(tester, id) : card(id).pictureRect;
      final before = rect();
      const by = Offset(75, 35);
      await tester.drag(pill(id), by, kind: PointerDeviceKind.mouse);
      await settle(tester);
      expect(rect(), before.shift(by));
      expect(grip(id), findsNothing);
      await press(tester, pill(id));
      await tester.drag(grip(id), by);
      await settle(tester);
      expect(rect(), before.shift(by * 2));
      await press(tester, find.byType(EmbedTitle));
      await tester.enterText(find.byType(TextField), 'Plan');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      expect(core.listEmbeds().single.name, 'Plan');
    });
  }

  test('an unscaled website and prompt fit the free phone width without changing saved geometry', () {
    const phone = Rect.fromLTRB(62, 0, 273, 812);
    const desktop = Rect.fromLTWH(0, 0, 1280, 812);
    const saved = Rect.fromLTWH(80, 120, 420, 360);
    for (final kind in [core.EmbedKind.web, core.EmbedKind.visual]) {
      FloatingFit fit(Rect area) => fitFloating(saved, area, phone: area == phone, kind: kind, pageWidth: saved.width);
      expect(fit(phone).rect.right, phone.right);
      expect(fit(phone).rect.left, phone.left);
      expect(fit(phone).zoom, 1);
      expect(fit(desktop).rect, saved);
    }
  });

  testWidgets('moving a fitted website on a phone preserves its saved size', (tester) async {
    await openCanvas(tester, size: const Size(375, 812));
    final id = core.addWeb(name: 'Site', address: 'https://example.org/', rect: [100, 160, 440, 360])!;
    coreChanged(tester);
    await settle(tester);
    core.FloatingEmbedOut saved() => core.frame(width: 375, height: 812, frameIntervalUs: BigInt.zero).floatingEmbeds.single;
    final before = saved();
    await tester.drag(pillOf(id), const Offset(0, 64));
    await settle(tester);
    final after = saved();
    expect(floatingRectOf(after).top, greaterThan(floatingRectOf(before).top));
    expect(floatingRectOf(after).size, floatingRectOf(before).size);
    expect(after.pageWidth, before.pageWidth);
  });

  testWidgets('only gauge labels touching open controls disappear on a phone', (tester) async {
    await openCanvas(tester, size: const Size(375, 812), deviceSettings: const DeviceSettings(
      penPopupShown: true, floatingPaletteVisible: false, defaultToolPosition: ToolPosition.left,
      zoomGaugePosition: ZoomGaugePosition.right,
    ));
    final gauge = find.byKey(const ValueKey('depth-gauge'));
    final id = await addImage(tester, zoom: 1);
    expect(core.resizePinnedEmbed(id: id, rect: [100, 300, 170, 90], width: 170, commit: true), isTrue);
    coreChanged(tester);
    await settlePill(tester);
    final labels = find.descendant(of: gauge, matching: find.byType(ZoomLabel));
    final ticks = labels.evaluate().where((e) => tester.getCenter(find.byWidget(e.widget)).dx < 320).toList();
    expect(ticks.length, greaterThan(2));
    final tick = find.byWidget(ticks[1].widget);
    final point = tester.getCenter(tick);
    final text = tester.widget<ZoomLabel>(tick).readout;
    for (final onBar in [true, false]) {
      final top = point.dy + (onBar ? 24 : -90);
      expect(core.resizePinnedEmbed(id: id, rect: [point.dx - 170, top, 170, 90], width: 170, commit: true), isTrue);
      coreChanged(tester);
      await settle(tester);
      await openPill(tester, id);
      expect(gauge, findsOneWidget);
      expect(tester.getRect(onBar ? faceOf(id) : find.byKey(ValueKey('pinned-resize-$id'))).contains(point), isTrue);
      final label = find.descendant(of: gauge, matching: find.byWidgetPredicate((w) => w is ZoomLabel && w.readout == text));
      bool painted(Finder finder) {
        var child = tester.renderObject(finder);
        while (child.parent != null) {
          final parent = child.parent!;
          if (!parent.paintsChild(child)) return false;
          child = parent;
        }
        return true;
      }
      expect(painted(label), isFalse, reason: "$onBar $point $text");
      expect(painted(labels.first), isTrue);
      for (final dy in [160, 0]) {
        expect(core.resizePinnedEmbed(id: id, rect: [point.dx - 170, top + dy, 170, 90], width: 170, commit: true), isTrue);
        coreChanged(tester);
        await settle(tester);
        expect(gripOf(id), findsOneWidget);
        expect(painted(label), dy != 0);
      }
      await press(tester, gripOf(id));
      expect(painted(label), isTrue);
    }
  });

  testWidgets('a two finger pan keeps the pinned pill open until a canvas tap', (tester) async {
    await openCanvas(tester);
    final id = await image(tester);
    await openPill(tester, id);
    final zoom = core.zoomGauge().currentLog10;
    final a = await tester.startGesture(const Offset(920, 370));
    final b = await tester.startGesture(const Offset(1020, 370));
    await a.moveBy(const Offset(24, 20));
    await b.moveBy(const Offset(24, 20));
    await b.up();
    await a.up();
    await settle(tester);
    expect(core.zoomGauge().currentLog10, closeTo(zoom, 1e-9));
    expect(gripOf(id), findsOneWidget);
    await tester.tapAt(const Offset(950, 450));
    await settle(tester);
    expect(gripOf(id), findsNothing);
  });

  testWidgets('pan keeps the pill and menus open and zoom dismisses them', (tester) async {
    await openCanvas(tester);
    final id = await image(tester);
    for (final layers in [false, true]) {
      await openSettings(tester, id);
      if (layers) await press(tester, find.text('Layer'));
      final menu = layers ? find.byKey(const ValueKey('layer-menu')) : find.text('Clone');
      core.pan(dx: 15, dy: 20);
      coreChanged(tester);
      await settle(tester);
      expect(menu, findsOneWidget);
      expect(grip(id), findsOneWidget);
      core.zoomAt(x: 670, y: 380, factor: .9);
      coreChanged(tester);
      await settle(tester);
      expect(menu, findsNothing);
      expect(grip(id), findsNothing);
      expect(pill(id), findsOneWidget);
    }
  });

  testWidgets('the two handles straddle the lower corners at each zoom', (tester) async {
    await openCanvas(tester);
    final id = await image(tester);
    for (final factor in [.5, 2.0, 2.0]) {
      core.zoomAt(x: 670, y: 380, factor: factor);
      coreChanged(tester);
      await settle(tester);
      await press(tester, pill(id));
      final rect = card(id).pictureRect;
      expect(tester.getCenter(find.byKey(ValueKey('pinned-scale-$id'))), rect.bottomLeft);
      expect(tester.getCenter(find.byKey(ValueKey('pinned-resize-$id'))), rect.bottomRight);
      await press(tester, grip(id));
    }
  });

  for (final mode in ['floating', 'pinned', 'full']) {
    testWidgets('PDF pill sizes at three zooms, $mode', (tester) async {
      final id = pdf.add();
      if (mode != 'floating') expect(core.pinEmbed(id: id, shown: [390, 210, 440, 360]), isTrue);
      if (mode == 'full') expect(core.setPdfLength(id: id, height: 2400), isTrue);
      await pdf.open(tester);
      await checkSizes(tester, id);
      await openPill(tester, id);
      checkPin(tester, id, floating: mode == 'floating');
      await checkClipboard(tester, id);
      await pdf.close(tester);
    });
  }

  for (final pinned in [true, false]) {
    testWidgets('PDF bar stays inside a 375 px view, pinned $pinned', (tester) async {
      const size = Size(375, 812);
      core.frame(width: 375, height: 812, frameIntervalUs: BigInt.zero);
      final id = pdf.add();
      if (pinned) expect(core.pinEmbed(id: id, shown: [120, 20, 350, 360]), isTrue);
      await pdf.open(tester, size: size);
      await press(tester, pill(id));
      final bar = tester.getRect(pill(id));
      expect(bar.left, greaterThanOrEqualTo(0));
      expect(bar.right, lessThanOrEqualTo(size.width));
      expect(bar.top, greaterThanOrEqualTo(0));
      expect(find.byTooltip('Search'), findsOneWidget);
      if (pinned) {
        await press(tester, pillButton(id, 'More'));
        expect(find.byTooltip('Show full length'), findsOneWidget);
      }
      expect(find.byTooltip('Snap window'), findsNothing);
      await pdf.close(tester);
    });
  }

  testWidgets('both full length corners scale from the opposite side of the first page', (tester) async {
    final id = pdf.add(link: 'reading.pdf', pages: [(0, 12)]);
    expect(core.pinEmbed(id: id, shown: [310, 90, 360, 440], width: 360), isTrue);
    expect(core.setPdfLength(id: id, height: 2400), isTrue);
    await pdf.open(tester);
    await press(tester, pill(id));
    Rect rect() => core.frame(width: 1200, height: 800, frameIntervalUs: BigInt.zero).pinned.single.pictureRect;
    for (final left in [true, false]) {
      final before = rect();
      final handle = find.byKey(ValueKey('pinned-${left ? 'scale' : 'resize'}-$id'));
      final center = tester.getCenter(handle);
      expect(center.dx, closeTo(left ? before.left : before.right, .01));
      expect(center.dy, closeTo(before.top + (12 + 516 * 600 / 440) * before.width / 540, 1));
      await tester.drag(handle, Offset(left ? -24 : 24, 32));
      await settle(tester);
      final after = rect();
      expect(after.width, greaterThan(before.width));
      expect(after.size.aspectRatio, closeTo(before.size.aspectRatio, .00001));
      expect(after.top, before.top);
      expect(left ? after.right : after.left, closeTo(left ? before.right : before.left, .01));
    }
    await pdf.close(tester);
  });

  testWidgets('a narrow bar clears the pen palette when it cannot fit beside it', (tester) async {
    await openCanvas(tester, size: const Size(375, 820));
    final id = await image(tester, x: 70);
    expect(pill(id).hitTestable(), findsOneWidget);
    await press(tester, pill(id));
    expect(grip(id).hitTestable(), findsOneWidget);
    expect(pillButton(id, 'More').hitTestable(), findsOneWidget);
  });

  testWidgets('narrow PDF toolbar keeps the pin, contents and tool available', (tester) async {
    core.frame(width: 375, height: 812, frameIntervalUs: BigInt.zero);
    final id = pdf.add();
    expect(core.pinEmbed(id: id, shown: [10, 110, 350, 360]), isTrue);
    await pdf.open(tester, size: const Size(375, 812));
    await press(tester, pill(id));
    expect(tester.getSize(find.byType(EmbedTitle)).width, greaterThanOrEqualTo(88));
    expect(find.byTooltip('Float on screen'), findsOneWidget);
    expect(find.byTooltip('Contents and marks'), findsOneWidget);
    expect(find.text('Use'), findsNothing);
    expect(find.text('Done'), findsNothing);
    expect(find.bySemanticsLabel(RegExp(r'^(Use |Done using )')), findsNothing);
    expect(find.byKey(const ValueKey('pdf-tool')), findsOneWidget);
    await pdf.close(tester);
  });

  for (final floating in [false, true]) {
    for (final hand in [false, true]) {
      testWidgets('pen owns resting pill and open grip, floating $floating hand $hand', (tester) async {
        await openCanvas(tester);
        final id = await image(tester, floating: floating);
        if (hand) await press(tester, find.byTooltip('Hand'));
        final view = core.frame(width: 1440, height: 900, frameIntervalUs: BigInt.zero).viewRevision;
        Rect rect() => floating ? pictureRect(tester, id) : card(id).pictureRect;
        const by = Offset(40, 10);
        const pen = PointerDeviceKind.stylus;
        final before = rect();
        final cancelled = await tester.startGesture(tester.getCenter(pill(id)), kind: pen);
        await cancelled.moveBy(by);
        await tester.pump();
        await cancelled.cancel();
        await settle(tester);
        expect(rect(), before);
        await tester.drag(pill(id), by, kind: pen);
        await settle(tester);
        expect(rect(), before.shift(by));
        expect(grip(id), findsNothing);
        await tester.tapAt(tester.getCenter(pill(id)), kind: pen);
        await settle(tester);
        await tester.drag(grip(id), -by, kind: pen);
        await settle(tester);
        expect(rect(), before);
        expect(grip(id), findsOneWidget);
        expect(core.debugSessionStats().strokeCount, BigInt.zero);
        expect(core.frame(width: 1440, height: 900, frameIntervalUs: BigInt.zero).viewRevision, view);
      });
    }
  }

  testWidgets('floating corners resize while the pill stays open', (tester) async {
    await openCanvas(tester);
    final id = await image(tester, floating: true);
    await press(tester, pill(id));
    final before = pictureRect(tester, id);
    final right = find.byKey(const ValueKey('floating-resize'));
    final left = find.byKey(const ValueKey('floating-scale'));
    expect(tester.getCenter(right), before.bottomRight);
    expect(tester.getCenter(left), before.bottomLeft);
    await tester.drag(right, const Offset(25, 0));
    await settle(tester);
    expect(pictureRect(tester, id).width, before.width + 25);
    expect(pictureRect(tester, id).height, before.height);
    expect(grip(id), findsOneWidget);
  });

  testWidgets('pinned tools fade in only after the pill has started widening', (tester) async {
    await openCanvas(tester);
    final id = await image(tester);
    final face = find.byKey(ValueKey('embed-pill-face-$id'));
    expect(tester.getSize(face), const Size(40, 5));
    await tester.tap(pill(id));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    expect(tester.getSize(face).width, inExclusiveRange(40, 234));
    final fade = find.descendant(of: face, matching: find.byType(Opacity)).first;
    expect(tester.widget<Opacity>(fade).opacity, 0);
    await tester.pump(const Duration(milliseconds: 170));
    expect(tester.getSize(face), const Size(234, 38));
    expect(tester.widget<Opacity>(fade).opacity, 1);
  });
}
