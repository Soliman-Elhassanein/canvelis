import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/embeds/floating_layer.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const size = Size(1440, 900);

Rect? pinnedRect() {
  final frame = core.frame(
    width: size.width,
    height: size.height,
    frameIntervalUs: BigInt.zero,
  );
  final embeds = [
    ...frame.pinnedEmbeds,
    for (final p in frame.pages) ...p.pinnedEmbeds,
  ];
  if (embeds.isEmpty) return null;
  final r = embeds.single.rect;
  return Rect.fromLTWH(r[0], r[1], r[2], r[3]);
}

void expectNear(Rect a, Rect b) {
  for (final (x, y) in [
    (a.left, b.left),
    (a.top, b.top),
    (a.width, b.width),
    (a.height, b.height),
  ]) {
    expect((x - y).abs(), lessThanOrEqualTo(1), reason: '$a vs $b');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets(
    'float and pin draw the same decoded image in every frame, with no blank frame',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        await switchBothWays(tester);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}

Future<void> switchBothWays(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  core.loadScene(seed: BigInt.zero, strokes: 0);
  await tester.pumpWidget(
    MaterialApp(
      home: CanvasScreen(
        inkLayer: false,
        settings: const DeviceSettings(
          penPopupShown: true,
          defaultToolPosition: ToolPosition.left,
          seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
        ),
        onUpdateSettings: (next) async => next,
      ),
    ),
  );
  await tester.pump();

  final png = await tester.runAsync(
    () => File('test/fixtures/embeds/clean/opaque.png').readAsBytes(),
  );
  final ticket = core.beginAddImages();
  final intake = await tester.runAsync(
    () => core.intakeBytes(
      bytes: png!,
      budgetLeft: core.addBudget(ticket: ticket),
    ),
  );
  final added = core
      .addImages(ticket: ticket, items: [intake!.item!])
      .added
      .single;
  core.zoomAt(x: size.width / 2, y: size.height / 2, factor: 3);
  await tester.tap(find.byTooltip('Select'));
  core.selectEmbeds(ids: [added]);
  await tester.pump();

  final images = tester
      .widget<FloatingLayer>(find.byType(FloatingLayer))
      .images;
  final pinned = pinnedRect()!;
  final assetId = core.listEmbeds().single.assetId;
  ui.Image? decoded;
  for (var i = 0; i < 50 && decoded == null; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
    decoded = images.lookup(assetId, pinned.longestSide, 1);
  }
  expect(decoded, isNotNull);
  expect(images.failed(assetId), isFalse);

  /// The one place the embed is drawn this frame, and the image drawn there.
  (Rect, ui.Image?) shown() {
    final picture = find.byKey(ValueKey('floating-picture-$added'));
    final pin = pinnedRect();
    expect(
      picture.evaluate().length + (pin == null ? 0 : 1),
      1,
      reason: 'drawn once, in one mode',
    );
    final rect = pin ?? tester.getRect(picture);
    return (rect, images.lookup(assetId, rect.longestSide, 1));
  }

  Future<void> frames(Rect at) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      final (rect, image) = shown();
      expectNear(rect, at);
      expect(
        identical(image, decoded),
        isTrue,
        reason: 'no decode and no placeholder',
      );
    }
  }

  await frames(pinned);
  await tester.tap(find.byTooltip('Float on screen'));
  await tester.pump();
  await frames(pinned);

  final floating = tester.getRect(
    find.byKey(ValueKey('floating-picture-$added')),
  );
  await tester.tapAt(floating.center);
  await tester.pump(const Duration(milliseconds: 100));
  await tester.tapAt(floating.center);
  await tester.pump();
  await tester.tap(find.byTooltip('Pin to canvas'));
  await tester.pump();
  await frames(floating);

  core.undo();
  await tester.pump();
  await frames(floating);
  core.undo();
  await tester.pump();
  await frames(pinned);
}
