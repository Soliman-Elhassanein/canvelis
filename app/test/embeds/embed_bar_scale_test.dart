import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pills.dart';
import '../support/pump.dart';
import '../support/web_pages.dart';

const _viewport = Size(1440, 900);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late WebCanvas canvas;

  Future<void> redraw(WidgetTester tester) async {
    coreChanged(tester);
    await tester.pump();
    await tester.pump();
  }

  Future<void> open(WidgetTester tester, {double uiScale = 1}) async {
    await tester.pumpWidget(const SizedBox());
    canvas = WebCanvas(tester, uiScale: uiScale, size: _viewport * uiScale);
    await canvas.show();
  }

  Future<int> addImage(WidgetTester tester, Uint8List bytes) async {
    final ticket = core.beginAddImages();
    final intake = (await tester.runAsync(() => core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket))))!;
    final id = core.addImages(ticket: ticket, items: [intake.item!]).added.single;
    await redraw(tester);
    return id;
  }

  Future<int> smallImage(WidgetTester tester) =>
      addImage(tester, File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync());

  core.EmbedFrame card(int id) => canvas.frame.pinned.firstWhere((embed) => embed.id == id);

  Future<void> zoomTo(WidgetTester tester, int id, double width) async {
    final picture = card(id).pictureRect;
    core.zoomAt(x: picture.center.dx, y: picture.center.dy, factor: width / picture.width);
    await redraw(tester);
    await settlePill(tester);
    expect(card(id).pictureRect.width, closeTo(width, .1));
  }

  double pinnedBar(WidgetTester tester, int id) => tester.getRect(faceOf(id)).height / canvas.uiScale;

  Future<void> select(WidgetTester tester, int id) async {
    core.selectEmbeds(ids: [id]);
    await redraw(tester);
    await openPill(tester, id);
  }

  Future<void> drag(WidgetTester tester, String mark, Offset by) async {
    final from = tester.getCenter(find.byKey(ValueKey(mark)));
    final gesture = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
    for (var step = 1; step <= 4; step++) {
      await gesture.moveTo(from + canvas.on(by) * (step / 4));
      await tester.pump();
    }
    await gesture.up();
    await redraw(tester);
  }

  final kinds = <String, Future<int> Function(WidgetTester)>{
    'image': smallImage,
    'website': (_) => canvas.pin('a.example', const Rect.fromLTWH(550, 300, 340, 300)),
  };

  testWidgets('a narrow website keeps the address reachable until its picture is shorter than the bar', (tester) async {
    await open(tester);
    final id = await canvas.pin('a.example', const Rect.fromLTWH(550, 300, 340, 400));
    for (final width in [304.0, 160.0, 112.0, 80.0, 56.0]) {
      expect(core.resizePinnedEmbed(id: id, rect: [550, 300, width, 100], commit: true), isTrue);
      await redraw(tester);
      await openPill(tester, id);
      expect(pinnedBar(tester, id), closeTo(38, .01));
      expect(find.byKey(const ValueKey('web-address')), findsOneWidget);
      expect(find.byTooltip('Reload'), findsOneWidget);
    }
    expect(core.resizePinnedEmbed(id: id, rect: [550, 300, 160, 48], commit: true), isTrue);
    await redraw(tester);
    expect(faceOf(id), findsOneWidget);
    await canvas.close();
  }, variant: onLinux);

  for (final MapEntry(key: kind, value: add) in kinds.entries) {
    testWidgets('the bar of a pinned $kind fits its height at every canvas zoom', (tester) async {
      await open(tester);
      final id = await add(tester);
      for (final zoom in const [.2, .4, 1.0, 3.0]) {
        await zoomTo(tester, id, 700 * zoom);
        expect(pinnedBar(tester, id), lessThanOrEqualTo(5), reason: 'at $zoom');
      }
      await canvas.close();
    }, variant: onLinux);

    testWidgets('the left corner of a pinned $kind and the right corner keep the bar height', (tester) async {
      for (final uiScale in const [1.0, 1.5]) {
        await open(tester, uiScale: uiScale);
        final id = await add(tester);
        await zoomTo(tester, id, 500);
        await select(tester, id);
        final first = card(id).pictureRect;

        await drag(tester, 'pinned-scale-$id', Offset(-100, 100 * first.height / first.width));
        final scaled = card(id).pictureRect;
        expect(scaled.width, closeTo(600, 1), reason: '$uiScale');
        expect(pinnedBar(tester, id), closeTo(38, 1e-4), reason: '$uiScale');

        final bar = pinnedBar(tester, id);
        await drag(tester, 'pinned-resize-$id', const Offset(90, 40));
        expect(card(id).pictureRect.size, within(distance: 1, from: scaled.size + const Offset(90, 40)), reason: '$uiScale');
        expect(pinnedBar(tester, id), closeTo(bar, .05), reason: '$uiScale');
        await zoomTo(tester, id, 1000);
        expect(gripOf(id), findsNothing);
        await openPill(tester, id);
        expect(pinnedBar(tester, id), closeTo(38, 1e-4), reason: '$uiScale');

        core.undo();
        await redraw(tester);
        expect(pinnedBar(tester, id), closeTo(38, 1e-4), reason: 'undone at $uiScale');
        core.redo();
        await redraw(tester);
        expect(pinnedBar(tester, id), closeTo(38, 1e-4), reason: 'done again at $uiScale');
      }
      await canvas.close();
    }, variant: onLinux);
  }

  testWidgets('an image scales its floating bar and restores fixed height when pinned, copied and reopened', (tester) async {
    for (final uiScale in const [1.0, 1.5]) {
      await open(tester, uiScale: uiScale);
      final id = await smallImage(tester);
      await zoomTo(tester, id, 500);
      await select(tester, id);
      final pin = tester.element(find.descendant(of: faceOf(id), matching: find.byIcon(Icons.push_pin)));
      expect(IconTheme.of(pin).color, Colors.black);
      final highlight = find.descendant(of: find.widgetWithIcon(IconButton, Icons.push_pin), matching: find.byType(Material));
      expect(tester.widget<Material>(highlight).color, BrandTokens.of(pin).selected);
      expect(tester.getSize(highlight), const Size.square(28));
      expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.push_pin)).isSelected, isTrue);
      await tester.tap(find.byTooltip('Float on screen'));
      await redraw(tester);
      await openPill(tester, id);
      expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.push_pin_outlined)).isSelected, isFalse);
      final unpinned = find.descendant(of: find.widgetWithIcon(IconButton, Icons.push_pin_outlined), matching: find.byType(Material));
      expect(tester.widget<Material>(unpinned).color, Colors.transparent);
      expect(pinnedBar(tester, id), closeTo(38, 1e-3), reason: '$uiScale');

      final picture = find.byKey(ValueKey('floating-picture-$id'));
      core.moveFloatingEmbed(id: id, rect: [500, 0, 500, 375], commit: true);
      await redraw(tester);
      final before = tester.getRect(picture);
      final card = before;
      final by = Offset(-60, 60 * card.height / card.width);
      await drag(tester, 'floating-scale', by);
      expect(tester.getSize(picture).width, closeTo(560, 1), reason: '$uiScale');
      expect(tester.getRect(picture).bottomLeft, within(distance: 1, from: before.bottomLeft + canvas.on(by)), reason: '$uiScale');
      await openPill(tester, id);
      expect(pinnedBar(tester, id), closeTo(38, 1e-3), reason: '$uiScale');

      final bar = tester.getRect(faceOf(id)).height;
      await drag(tester, 'floating-resize', const Offset(-120, -30));
      expect(tester.getSize(picture).width, closeTo(440, 1), reason: '$uiScale');
      expect(tester.getRect(faceOf(id)).height, closeTo(bar, .05), reason: '$uiScale');
      await pillAction(tester, id, 'Pin to canvas');
      await redraw(tester);
      expect(pinnedBar(tester, id), closeTo(5, 1e-3), reason: '$uiScale');

      await select(tester, id);
      expect(core.copySelection(), isTrue);
      await zoomTo(tester, id, 300);
      core.paste(x: 900, y: 500);
      await redraw(tester);
      final copy = canvas.frame.pinned.last;
      expect(copy.id, isNot(id));
      await settlePill(tester);
      expect(pinnedBar(tester, copy.id), closeTo(38, 1e-3), reason: '$uiScale');

      final saved = (await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16))))!;
      await canvas.close();
      await open(tester, uiScale: uiScale);
      await tester.runAsync(() => core.openDocument(bytes: saved));
      await redraw(tester);
      await settlePill(tester);
      for (final embed in [id, copy.id]) {
        expect(pinnedBar(tester, embed), closeTo(5, 1e-3), reason: 'reopened at $uiScale');
      }
    }
    await canvas.close();
  }, variant: onLinux);

  testWidgets('a big photo starts with a bar of its own size on screen, whatever the canvas zoom', (tester) async {
    final photo = (await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(webPicture, BlendMode.src);
      final image = await recorder.endRecording().toImage(2000, 1500);
      return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    }))!;
    for (final zoom in const [.1, 1.0, 8.0]) {
      await open(tester);
      core.zoomAt(x: 720, y: 450, factor: zoom);
      final id = await addImage(tester, photo);
      expect(card(id).pictureRect.width, closeTo(720, 1));
      expect(pinnedBar(tester, id), closeTo(5, .05), reason: 'at $zoom');
    }
    await canvas.close();
  }, variant: onLinux);

  testWidgets('images of an older file open with a fitted bar', (tester) async {
    await open(tester);
    final older = File('test/fixtures/corpus/images_pinned_floating.cnvl').readAsBytesSync();
    expect(older[4], lessThan(11));
    await tester.runAsync(() => core.openDocument(bytes: older));
    await redraw(tester);
    for (final embed in canvas.frame.pinned) {
      core.goToEmbed(id: embed.id, width: _viewport.width, height: _viewport.height);
      for (final width in const [200.0, 700.0, 2800.0]) {
        await zoomTo(tester, embed.id, width);
        expect(pinnedBar(tester, embed.id), gripOf(embed.id).evaluate().isEmpty ? lessThanOrEqualTo(5) : closeTo(38, .01), reason: '${embed.name} at $width');
      }
    }
    await canvas.close();
  }, variant: onLinux);
}
