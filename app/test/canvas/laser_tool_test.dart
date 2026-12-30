import 'dart:typed_data';

import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/web_pages.dart';

Future<Uint8List> _document(WidgetTester tester) async =>
    (await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16))))!;

Future<Uint8List> _pixels(WidgetTester tester, Offset at) async {
  final layer = tester.binding.renderViews.first.debugLayer! as OffsetLayer;
  return (await tester.runAsync(() async {
    final image = await layer.toImage(Rect.fromCenter(center: at, width: 18, height: 18));
    try {
      return (await image.toByteData())!.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }))!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  const settings = DeviceSettings(
    penPopupShown: true,
    seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
    defaultToolPosition: ToolPosition.left,
  );

  for (final paged in [false, true]) {
    final space = paged ? 'paged' : 'endless';
    for (final (size, kind) in [
      (const Size(375, 812), PointerDeviceKind.touch),
      (const Size(820, 1180), PointerDeviceKind.stylus),
      (const Size(1440, 900), PointerDeviceKind.mouse),
    ]) {
      testWidgets('$space Laser with ${kind.name} leaves the pen stroke next to undo', (tester) async {
        final canvas = WebCanvas(tester, size: size);
        final compact = size.width == 375;
        await canvas.show(paged: paged, settings: settings.copyWith(compact: compact));

        Future<void> choose(String name) async {
          if (compact) {
            await tester.tap(find.byTooltip(RegExp('^Tools, ')));
            await tester.pump();
          }
          await tester.tap(find.byTooltip(name).last);
          await tester.pump();
          if (compact) expect(find.byTooltip('Tools, $name'), findsOneWidget);
        }

        final center = size.center(Offset.zero);
        final pen = center - const Offset(0, 70);
        final line = [pen - const Offset(60, 0), pen, pen + const Offset(60, 0)];
        await canvas.stroke(line);
        expect(core.canUndo(), isTrue);
        if (!compact) expect(find.byKey(const ValueKey('dock-tip-laser')), findsOneWidget);
        await choose('Laser');
        final zoom = core.zoomReadout();
        await canvas.wheel(center, by: -60);
        await tester.pumpAndSettle();
        expect(core.zoomReadout(), isNot(zoom));

        final before = await _document(tester);
        final camera = core.navigationRevision();
        final paper = await _pixels(tester, center);
        final middle = center + const Offset(40, 0);
        final middlePaper = await _pixels(tester, middle);
        final end = center + const Offset(80, 0);
        final endPaper = await _pixels(tester, end);
        final pointer = await canvas.down(center, kind: kind);
        await tester.pump();
        expect(await _pixels(tester, center), isNot(equals(paper)));
        await pointer.moveTo(end);
        await tester.pump();
        expect(await _pixels(tester, middle), isNot(equals(middlePaper)));
        expect(await _pixels(tester, end), isNot(equals(endPaper)));
        await pointer.up();
        await tester.pump();
        await canvas.press(center, kind: kind);
        await canvas.stroke([center - const Offset(80, 0), center, end], kind: kind);
        await tester.pumpAndSettle();
        expect(await _pixels(tester, center), paper);
        expect(await _pixels(tester, end), endPaper);
        expect(core.navigationRevision(), camera);
        expect(await _document(tester), before);

        await tester.tap(find.byTooltip('Undo'));
        await tester.pump();
        expect(core.canUndo(), isFalse);
        expect(core.canRedo(), isTrue);
        expect(await _document(tester), isNot(equals(before)));
        await choose('Pen');
        await canvas.stroke(line, kind: kind);
        expect(core.canUndo(), isTrue);
        expect(core.canRedo(), isFalse);
        await canvas.close();
      });
    }

    testWidgets('$space Laser clears on cancel and when switching during a drag', (tester) async {
      final canvas = WebCanvas(tester);
      await canvas.show(paged: paged, settings: settings);
      await canvas.tool('Laser');
      await tester.pumpAndSettle();
      const at = Offset(600, 400);
      const end = Offset(720, 400);
      final paper = await _pixels(tester, end);
      final before = await _document(tester);
      for (final cancel in [true, false]) {
        final pointer = await canvas.down(at, kind: PointerDeviceKind.touch);
        await pointer.moveTo(end);
        await tester.pump();
        expect(await _pixels(tester, end), isNot(equals(paper)));
        if (cancel) {
          await pointer.cancel();
        } else {
          await canvas.tool('Highlighter');
          await pointer.moveBy(const Offset(0, 40));
          await pointer.up();
        }
        await tester.pumpAndSettle();
        expect(await _pixels(tester, end), paper);
        expect(await _document(tester), before);
        expect(core.canUndo(), isFalse);
      }
      await canvas.stroke([at, at + const Offset(100, 0)]);
      expect(core.canUndo(), isTrue);
      await canvas.close();
    });
  }

  testWidgets('a pinch clears the pointer and keeps Laser selected', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(settings: settings);
    await canvas.tool('Laser');
    const at = Offset(500, 400);
    final paper = await _pixels(tester, at);
    final zoom = core.zoomReadout();
    final first = await canvas.down(at, kind: PointerDeviceKind.touch);
    expect(await _pixels(tester, at), isNot(equals(paper)));
    final second = await canvas.down(const Offset(700, 400), kind: PointerDeviceKind.touch);
    expect(await _pixels(tester, at), paper);
    await second.moveBy(const Offset(100, 0));
    await second.up();
    await first.up();
    await tester.pumpAndSettle();
    expect(core.zoomReadout(), isNot(zoom));
    final again = await canvas.down(at);
    expect(await _pixels(tester, at), isNot(equals(paper)));
    await again.cancel();
    await tester.pumpAndSettle();
    expect(core.canUndo(), isFalse);
    await canvas.close();
  });

  Future<void> chooseRed(WidgetTester tester, WebCanvas canvas) async {
    await canvas.tool('Highlighter');
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('tool-settings-button')));
    await tester.pump();
    expect(find.text('Highlight'), findsOneWidget);
    await tester.tap(find.text('Red trail'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Close presets'));
    await tester.pumpAndSettle();
  }

  testWidgets('Laser and Red trail leave exported ink unchanged while pointing and fading', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(settings: settings);
    await canvas.stroke(const [Offset(500, 400), Offset(700, 400)]);
    Future<Uint8List> exportInk() async => (await tester.runAsync(() async {
      final snapshot = core.exportSnapshot(viewportW: canvas.size.width, viewportH: canvas.size.height);
      try {
        final exporter = CanvasExport(snapshot: snapshot, pages: false, overlap: settings.highlighterOverlap, screenPng: null);
        return await exporter.bytes(const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas));
      } finally {
        snapshot.dispose();
      }
    }))!;
    final before = await exportInk();
    expect(before, isNotEmpty);
    await canvas.tool('Laser');
    final pointer = await canvas.down(const Offset(520, 400));
    await pointer.moveTo(const Offset(680, 400));
    await tester.pump();
    expect(await exportInk(), before);
    await pointer.up();
    await tester.pumpAndSettle();
    await chooseRed(tester, canvas);
    final red = await canvas.down(const Offset(540, 400));
    await red.moveTo(const Offset(660, 400));
    await tester.pump();
    expect(await exportInk(), before);
    await red.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    expect(await exportInk(), before);
    await canvas.close();
  });

  testWidgets('Laser keeps one-finger navigation available when enabled', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(settings: settings.copyWith(fingerToPan: true));
    await canvas.tool('Laser');
    final camera = core.navigationRevision();
    await canvas.stroke(const [Offset(600, 400), Offset(700, 400), Offset(800, 400)], kind: PointerDeviceKind.touch);
    expect(core.navigationRevision(), isNot(camera));
    expect(core.canUndo(), isFalse);
    await canvas.close();
  });

  testWidgets('Red trail holds through pauses, fades independently and leaves no ink', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(settings: settings.copyWith(highlighterHoldToStraighten: true));
    await chooseRed(tester, canvas);
    const a = Offset(500, 400);
    const b = Offset(700, 400);
    final before = await _document(tester);
    final blank = await _pixels(tester, a);
    final other = await _pixels(tester, b);
    final pointer = await canvas.down(a);
    await pointer.moveBy(const Offset(100, 60));
    await tester.pump();
    final held = await _pixels(tester, a);
    expect(held, isNot(equals(blank)));
    await tester.pump(const Duration(seconds: 5));
    expect(await _pixels(tester, a), held);
    await pointer.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(await _pixels(tester, a), held);
    final second = await canvas.down(b);
    await tester.pump(const Duration(milliseconds: 450));
    expect(await _pixels(tester, a), isNot(equals(held)));
    expect(await _pixels(tester, a), isNot(equals(blank)));
    expect(await _pixels(tester, b), isNot(equals(other)));
    await second.cancel();
    await tester.pump();
    expect(await _pixels(tester, b), other);
    expect(await _pixels(tester, a), isNot(equals(blank)));
    await tester.pumpAndSettle();
    expect(await _pixels(tester, a), blank);
    expect(await _document(tester), before);
    expect(core.canUndo(), isFalse);
    await canvas.close();
  });

  testWidgets('a fresh canvas session restores ordinary Highlight', (tester) async {
    final first = WebCanvas(tester);
    await first.show(settings: settings);
    await chooseRed(tester, first);
    await first.press(const Offset(500, 400));
    expect(core.canUndo(), isFalse);
    await first.close();
    final next = WebCanvas(tester);
    await next.show(settings: settings);
    await next.tool('Highlighter');
    await next.stroke(const [Offset(500, 400), Offset(600, 400)]);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    expect(core.canUndo(), isTrue);
    await next.close();
  });
}
