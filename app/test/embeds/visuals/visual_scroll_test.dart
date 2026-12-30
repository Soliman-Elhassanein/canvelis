import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/embeds/visual_box.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

class _Page extends SealedPage {
  _Page(super.code, this.end);
  final double end;
  double top = 0;
  final wheels = <Map<String, Object?>>[];
  int touches = 0;
  bool opened = false;

  @override
  void resize(int width, int height, double scale) {
    if (opened) return;
    opened = true;
    scheduleMicrotask(report);
  }

  void report() {
    if (!disposed) onVisualEvent({'event': 'alive', 'top': top, 'end': end});
  }

  @override
  void tell(String what, [Map<String, Object?> values = const {}]) {
    if (what == 'touch' && values['phase'] == 'down') touches++;
    if (what == 'wheel') wheels.add(values);
    if (values['top'] case final num value) {
      top = value.toDouble();
      scheduleMicrotask(report);
    }
  }
}

Future<List<_Page>> _open(WidgetTester tester, double end, {bool fingerToPan = false, double width = 1280, double ratio = 1}) async {
  final pages = <_Page>[];
  await openCanvas(
    tester,
    blank: false,
    size: Size(width, 800),
    ratio: ratio,
    settings: DeviceSettings(
      fingerToPan: fingerToPan,
      visualHashes: {sha256.convert(utf8.encode('trusted')).toString()},
      floatingPaletteVisible: false,
      penPopupShown: true,
      seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
    ),
    startVisual: (code) {
      expectSync(code, 'trusted');
      final page = _Page(code, end);
      pages.add(page);
      return page;
    },
  );
  return pages;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  test('the helper can report only finite bounded scroll measurements', () {
    final page = _Page('test', 0);
    addTearDown(page.dispose);
    final readings = <(double, double)>[];
    page.measured = (top, end) => readings.add((top, end));
    for (final value in [double.nan, double.infinity, '10', null]) {
      page.onVisualEvent({'event': 'alive', 'top': value, 'end': 120});
      page.onVisualEvent({'event': 'alive', 'top': 0, 'end': value});
    }
    expect(readings, isEmpty);
    page.onVisualEvent({'event': 'alive', 'top': -1, 'end': 1e50});
    page.onVisualEvent({'event': 'alive', 'top': 100, 'end': 20});
    expect(readings, [(0.0, 33554432.0), (20.0, 20.0)]);
  });

  for (final (width, height) in [(610, 280), (720, 452)]) {
    testWidgets('Done before the resized frame refreshes only the last floating viewport at ${width}x$height', (tester) async {
      core.newCanvas();
      core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      final id = core.addVisual(name: 'Demo', code: 'trusted', rect: [200, 120, 480, 350]);
      final pages = await _open(tester, 0);
      final box = find.byType(VisualBox);
      final windows = tester.widget<VisualBox>(box).windows;
      final recorder = ui.PictureRecorder();
      Canvas(recorder)
        ..drawColor(Colors.black, BlendMode.src)
        ..drawCircle(const Offset(305, 140), 20, Paint()..color = Colors.red);
      final picture = recorder.endRecording();
      addTearDown(picture.dispose);
      windows.use(id);
      await frames(tester);
      final page = pages.single;
      page.picture.value = picture.toImageSync(480, 301);
      await settle(tester);
      final before = core.listEmbeds().single.assetId;
      expect(before, isNot(0));
      await openPill(tester, id);
      await tester.drag(find.byKey(const ValueKey('floating-resize')), Offset(width - 480.0, height - 301.0), kind: PointerDeviceKind.mouse);
      await frames(tester);
      expect(tester.getSize(box), Size(width.toDouble(), height.toDouble()));
      await tester.tap(find.text('Done'));
      await tester.pump();
      expect(windows.id, isNull);
      expect(page.disposed, isTrue);
      await frames(tester);
      expect(pages, hasLength(2));
      final refresh = pages.last;
      expect(core.listEmbeds().single.assetId, before);
      refresh.picture.value = picture.toImageSync(width, height);
      await settle(tester);
      await pumpUntil(tester, () => refresh.disposed);
      final asset = core.listEmbeds().single.assetId;
      expect(asset, isNot(before));
      final png = ByteData.sublistView(core.imageAssetBytes(assetId: asset)!);
      expect((png.getUint32(16), png.getUint32(20)), (width, height));
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  testWidgets('a fresh proportional resize at double density needs no refresh', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    final id = core.addVisual(name: 'Demo', code: 'trusted', rect: [200, 120, 480, 350]);
    final pages = await _open(tester, 0, ratio: 2);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
    windows.use(id);
    await frames(tester);
    await openPill(tester, id);
    await tester.drag(find.byKey(const ValueKey('floating-resize')), const Offset(240, 151), kind: PointerDeviceKind.mouse);
    await frames(tester);
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    addTearDown(picture.dispose);
    pages.single.picture.value = picture.toImageSync(1440, 904);
    await tester.tap(find.text('Done'));
    await settle(tester);
    expect(windows.id, isNull);
    expect(pages, hasLength(1));
    await pumpUntil(tester, () => core.listEmbeds().single.assetId != 0);
    final asset = core.listEmbeds().single.assetId;
    final png = ByteData.sublistView(core.imageAssetBytes(assetId: asset)!);
    expect((png.getUint32(16), png.getUint32(20)), (1440, 904));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('Escape exits Use directly after floating handle resize at $width', (tester) async {
      core.newCanvas();
      core.frame(width: width, height: 800, frameIntervalUs: BigInt.zero);
      final id = core.addVisual(name: 'Demo', code: 'trusted', rect: [(width - 340) / 2, 150, 340, 350]);
      final pages = await _open(tester, 0, width: width);
      final box = find.byType(VisualBox);
      final windows = tester.widget<VisualBox>(box).windows;
      windows.use(id);
      await frames(tester);
      await openPill(tester, id);
      await tester.tapAt(tester.getCenter(box), kind: PointerDeviceKind.mouse);
      await frames(tester);
      expect(windows.focus.hasFocus, isTrue);
      final before = tester.getSize(box);
      await tester.drag(find.byKey(const ValueKey('floating-resize')), const Offset(0, -40), kind: PointerDeviceKind.mouse);
      await frames(tester);
      expect(tester.getSize(box).height, lessThan(before.height));
      expect(windows.focus.hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await frames(tester);
      expect(windows.id, isNull);
      expect(pages.first.disposed, isTrue);
      await tester.pumpWidget(const SizedBox());
      expect(pages.every((page) => page.disposed), isTrue);
    }, skip: !Platform.isLinux);
  }

  testWidgets('zooming a pinned visual fully offscreen releases it without an automatic restart', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    const rect = [200.0, 120.0, 480.0, 350.0];
    final id = core.addVisual(name: 'Demo', code: 'trusted', rect: rect);
    expect(core.pinEmbed(id: id, shown: rect), isTrue);
    final pages = await _open(tester, 0);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
    windows.use(id);
    await frames(tester);
    for (final factor in [3.0, 1 / 3]) {
      core.zoomAt(x: 1200, y: 700, factor: factor);
      coreChanged(tester);
      await frames(tester);
      expect(windows.id, isNull);
      expect(pages.single.disposed, isTrue);
    }
    expect(find.byType(VisualBox), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a second resize and reactivation cancel pending Done pictures', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    final id = core.addVisual(name: 'Demo', code: 'trusted', rect: [200, 120, 480, 350]);
    final pages = await _open(tester, 0);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
    windows.use(id);
    await frames(tester);
    await openPill(tester, id);
    Future<void> widen() async {
      await tester.drag(find.byKey(const ValueKey('floating-resize')), const Offset(40, 0), kind: PointerDeviceKind.mouse);
      await frames(tester);
    }
    await widen();
    await tester.tap(find.text('Done'));
    await frames(tester);
    expect(pages, hasLength(2));
    await openPill(tester, id);
    await widen();
    expect(pages[1].disposed, isTrue);
    expect(pages, hasLength(3));
    windows.use(id);
    await frames(tester);
    expect(pages[2].disposed, isTrue);
    expect(pages, hasLength(4));
    expect(windows.page, same(pages.last));
    expect(core.listEmbeds().single.assetId, 0);
    await tester.pumpWidget(const SizedBox());
    expect(pages.every((page) => page.disposed), isTrue);
  }, skip: !Platform.isLinux);

  for (final pinned in [true, false]) {
    testWidgets('canvas zoom keeps the same interactive visual, pinned $pinned', (tester) async {
      core.newCanvas();
      core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      const rect = [200.0, 120.0, 480.0, 350.0];
      final id = core.addVisual(name: 'Demo', code: 'trusted', rect: rect);
      if (pinned) expect(core.pinEmbed(id: id, shown: rect), isTrue);
      final pages = await _open(tester, 0);
      final box = find.byType(VisualBox);
      final windows = tester.widget<VisualBox>(box).windows;
      windows.use(id);
      await frames(tester);
      final page = pages.single;
      core.zoomAt(x: 400, y: 300, factor: 1.125);
      coreChanged(tester);
      await frames(tester);
      expect(windows.page, same(page));
      await tester.tapAt(tester.getCenter(box));
      await frames(tester);
      expect(page.touches, 1);
      await tester.pumpWidget(const SizedBox());
      expect(page.disposed, isTrue);
    }, skip: !Platform.isLinux);

    testWidgets('outside drawing keeps Use until Done, pinned $pinned', (tester) async {
      core.newCanvas();
      core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      const rect = [200.0, 120.0, 480.0, 350.0];
      final id = core.addVisual(name: 'Demo', code: 'trusted', rect: rect);
      if (pinned) expect(core.pinEmbed(id: id, shown: rect), isTrue);
      final pages = await _open(tester, 0);
      final box = find.byType(VisualBox);
      final windows = tester.widget<VisualBox>(box).windows;
      windows.use(id);
      await frames(tester);
      final page = pages.single;
      await tester.dragFrom(const Offset(850, 350), const Offset(60, 40));
      await frames(tester);
      expect(core.debugSessionStats().strokeCount.toInt(), 1);
      expect(windows.page, same(page));
      await tester.tapAt(tester.getCenter(box));
      await frames(tester);
      expect(page.touches, 1);
      await openPill(tester, id);
      await tester.tap(find.text('Done'));
      await frames(tester);
      expect(page.disposed, isTrue);
      expect(windows.id, isNull);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);

    testWidgets('fractional zoom preserves rendered bounds across Use and Done, pinned $pinned', (tester) async {
      core.newCanvas();
      core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      const rect = [200.0, 120.0, 480.4, 349.6];
      final id = core.addVisual(name: 'Demo', code: 'trusted', rect: rect);
      const scaled = [200.0, 120.0, 480.4 * .8, 349.6 * .8];
      expect(core.moveFloatingEmbed(id: id, rect: scaled, width: 480.4, commit: true), isTrue);
      if (pinned) expect(core.pinEmbed(id: id, shown: scaled), isTrue);
      final pages = await _open(tester, 0);
      final box = find.byType(VisualBox);
      final windows = tester.widget<VisualBox>(box).windows;
      final bounds = Rect.fromPoints(tester.getTopLeft(box), tester.getBottomRight(box));
      expect(bounds.width, closeTo(384.32, .01));
      expect(bounds.height, closeTo(240.48, .01));
      final recorder = ui.PictureRecorder();
      Canvas(recorder)
        ..drawColor(Colors.black, BlendMode.src)
        ..drawCircle(const Offset(350, 207), 16, Paint()..color = const Color(0xffff0000));
      final picture = recorder.endRecording();
      addTearDown(picture.dispose);
      Future<void> check() async {
        await settle(tester);
        expect(Rect.fromPoints(tester.getTopLeft(box), tester.getBottomRight(box)), bounds);
        final shot = await look(tester);
        final bytes = (await tester.runAsync(() => shot.toByteData()))!;
        final center = bounds.topLeft + const Offset(350, 207);
        int red(int dx, int dy) => bytes.getUint8(((center.dy.round() + dy) * shot.width + center.dx.round() + dx) * 4);
        for (final direction in [-1, 1]) {
          expect(red(13 * direction, 0), greaterThan(220));
          expect(red(0, 13 * direction), greaterThan(220));
          expect(red(19 * direction, 0), lessThan(30));
          expect(red(0, 19 * direction), lessThan(30));
        }
        shot.dispose();
      }
      for (var i = 0; i < 2; i++) {
        windows.use(id);
        await frames(tester);
        pages.last.picture.value = picture.toImageSync(384, 241);
        await check();
        await tester.runAsync(windows.rest);
        await check();
      }
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);

    testWidgets('a resized approved visual refreshes only on release, pinned $pinned', (tester) async {
      core.newCanvas();
      core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      const rect = [200.0, 120.0, 480.0, 350.0];
      final id = core.addVisual(name: 'Demo', code: 'trusted', rect: rect);
      if (pinned) expect(core.pinEmbed(id: id, shown: rect), isTrue);
      final pages = await _open(tester, 0);
      if (pinned) {
        await tester.tap(find.byTooltip('Select'));
        core.selectEmbeds(ids: [id]);
        coreChanged(tester);
        await tester.pump();
      }
      await openPill(tester, id);
      final corner = find.byKey(ValueKey(pinned ? 'pinned-resize-$id' : 'floating-resize'));
      final drag = await tester.startGesture(tester.getCenter(corner), kind: PointerDeviceKind.mouse);
      await drag.moveBy(const Offset(70, 20));
      await frames(tester);
      expect(pages, isEmpty);
      await drag.up();
      await frames(tester);
      final page = pages.single;
      expect(page.opened, isTrue);
      const size = Size(550, 321);
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
      final picture = recorder.endRecording();
      final stale = picture.toImageSync(480, 301);
      page.picture.value = stale;
      await tester.pump(const Duration(milliseconds: 400));
      await frames(tester);
      expect(page.disposed, isFalse);
      expect(core.listEmbeds().single.assetId, 0);
      page.picture.value = picture.toImageSync(size.width.round(), size.height.round());
      stale.dispose();
      picture.dispose();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.runAsync(() async {
        for (var i = 0; i < 50 && core.listEmbeds().single.assetId == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await frames(tester);
      expect(core.listEmbeds().single.assetId, isNot(0));
      expect(page.disposed, isTrue);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  testWidgets('resizing skips unapproved code and undo cancels a pending picture', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    final id = core.addVisual(name: 'Demo', code: 'trusted', rect: [120, 120, 480, 350]);
    final other = core.addVisual(name: 'Unknown', code: 'other', rect: [700, 120, 480, 350]);
    final pages = await _open(tester, 0);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox).first).windows;
    windows.resized(other, const Size(540, 320));
    await frames(tester);
    expect(pages, isEmpty);
    await openPill(tester, id);
    await tester.drag(find.descendant(of: find.byKey(ValueKey('floating-controls-$id')),
        matching: find.byKey(const ValueKey('floating-resize'))), const Offset(60, 20), kind: PointerDeviceKind.mouse);
    await frames(tester);
    expect(pages.single.disposed, isFalse);
    core.undo();
    coreChanged(tester);
    await frames(tester);
    expect(pages.single.disposed, isTrue);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('reopening never measures unapproved code or edits the saved picture', (tester) async {
    core.newCanvas();
    final id = core.addVisual(name: '', code: 'trusted', rect: [80, 120, 480, 350]);
    final other = core.addVisual(name: '', code: 'other', rect: [650, 120, 480, 350]);
    final png = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
    expect(core.setVisualPicture(id: id, png: png), isTrue);
    await tester.runAsync(() async {
      final bytes = await core.saveDocument(canvasId: List.filled(16, 1));
      core.newCanvas();
      await core.openDocument(bytes: bytes);
    });
    final pages = await _open(tester, 0);
    core.FrameOut frame() => core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    int picture() => frame().floatingEmbeds.firstWhere((item) => item.id == id).assetId;
    final still = picture();
    expect(still, isNot(0));
    expect(core.canUndo(), isFalse);
    var tick = Duration.zero;
    Future<void> wheel(int target) async {
      tick += const Duration(seconds: 1);
      final at = tester.getCenter(find.byWidgetPredicate((w) => w is VisualBox && w.id == target));
      await tester.sendEventToBinding(
        PointerScrollEvent(timeStamp: tick, position: at, scrollDelta: const Offset(0, 30)),
      );
      await frames(tester, 8);
    }

    await wheel(other);
    expect(pages, isEmpty);
    await wheel(id);
    expect(pages.single.disposed, isTrue);
    expect(picture(), still);
    expect(core.canUndo(), isFalse);
    await wheel(id);
    expect(pages, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a pinch and a pen stroke stay on the canvas over a measured pinned visual', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    const rect = [200.0, 100.0, 480.0, 400.0];
    final id = core.addVisual(name: '', code: 'trusted', rect: rect);
    expect(core.pinEmbed(id: id, shown: rect), isTrue);
    final pages = await _open(tester, 300);
    final box = find.byType(VisualBox);
    final at = tester.getCenter(box);
    await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: const Offset(0, 20)));
    await frames(tester, 8);
    expect(pages.single.disposed, isTrue);
    final width = tester.getRect(box).width;
    final pad = TestPointer(9, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pad.panZoomStart(at));
    await tester.sendEventToBinding(pad.panZoomUpdate(at, scale: 1.2, pan: const Offset(0, -15)));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await frames(tester);
    expect(tester.getRect(box).width, greaterThan(width));
    final pen = await tester.startGesture(at, kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(0, 30));
    await frames(tester);
    expect(core.gestureActive(), isTrue);
    await pen.up();
    await frames(tester);
    expect(pages, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a canceled measurement leaves the next floating scroll free to start', (tester) async {
    core.newCanvas();
    final id = core.addVisual(name: '', code: 'trusted', rect: [180, 120, 480, 350]);
    final pages = await _open(tester, 300);
    final box = find.byType(VisualBox);
    final windows = tester.widget<VisualBox>(box).windows;
    windows.measure(id, tester.getSize(box), () => false, by: 10);
    await frames(tester);
    expect(pages, isEmpty);
    await tester.sendEventToBinding(PointerScrollEvent(position: tester.getCenter(box), scrollDelta: const Offset(0, 30)));
    await frames(tester, 8);
    expect(pages.single.top, 30);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('floating trackpad scroll measures immediately and changing size measures again', (tester) async {
    core.newCanvas();
    final id = core.addVisual(name: '', code: 'trusted', rect: [180, 120, 480, 350]);
    final pages = await _open(tester, 300);
    final box = find.byType(VisualBox);
    final pad = TestPointer(7, PointerDeviceKind.trackpad);
    final at = tester.getCenter(box);
    await tester.sendEventToBinding(pad.panZoomStart(at));
    await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -20)));
    await frames(tester, 8);
    expect(pages.single.top, 20);
    await tester.sendEventToBinding(pad.panZoomEnd());
    await frames(tester, 15);
    expect(pages.single.disposed, isTrue);
    expect(core.moveFloatingEmbed(id: id, rect: [180, 120, 480, 430], commit: true), isTrue);
    coreChanged(tester);
    await frames(tester);
    await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: const Offset(0, 30)));
    await frames(tester, 8);
    expect(pages, hasLength(2));
    expect(pages.last.top, 30);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  for (final pinned in [true, false]) {
    testWidgets('one finger draws over a resting visual and Hand scrolls it, pinned $pinned', (tester) async {
      core.newCanvas();
      core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      const rect = [200.0, 100.0, 480.0, 400.0];
      final id = core.addVisual(name: '', code: 'trusted', rect: rect);
      if (pinned) expect(core.pinEmbed(id: id, shown: rect), isTrue);
      final pages = await _open(tester, 300);
      final box = find.byType(VisualBox);
      final windows = tester.widget<VisualBox>(box).windows;
      windows.use(id);
      await frames(tester);
      await windows.rest();
      await frames(tester);
      Future<void> drag() async {
        await tester.dragFrom(tester.getCenter(box), const Offset(0, -48));
        await frames(tester, 8);
      }
      await drag();
      expect(core.debugSessionStats().strokeCount.toInt(), 1);
      expect(windows.id, isNull);
      expect(pages.single.top, 0);
      await tester.tap(find.byTooltip('Hand'));
      await frames(tester);
      await drag();
      expect(pages.last.top, greaterThan(0));
      expect(core.debugSessionStats().strokeCount.toInt(), 1);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);

    testWidgets('a known bottom keeps the wheel without restarting, pinned $pinned', (tester) async {
      core.newCanvas();
      core.FrameOut frame() => core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      frame();
      const rect = [200.0, 100.0, 480.0, 400.0];
      final id = core.addVisual(name: '', code: 'trusted', rect: rect);
      if (pinned) expect(core.pinEmbed(id: id, shown: rect), isTrue);
      final marker = core.addVisual(name: '', code: '', rect: [850, 180, 340, 200]);
      expect(core.pinEmbed(id: marker, shown: [850, 180, 340, 200]), isTrue);
      final pages = await _open(tester, 100);
      final box = find.byWidgetPredicate((w) => w is VisualBox && w.id == id);
      final windows = tester.widget<VisualBox>(box).windows;
      windows.use(id);
      await frames(tester);
      pages.single..top = 100..report();
      await windows.rest();
      await frames(tester);
      double width() => frame().pinnedEmbeds.firstWhere((e) => e.id == marker).rect[2];
      final original = width();
      await tester.sendEventToBinding(PointerScrollEvent(position: tester.getCenter(box), scrollDelta: const Offset(0, 60)));
      await frames(tester);
      expect(width(), original);
      expect(pages, hasLength(1));
      expect(windows.id, isNull);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);

    testWidgets('Use delivers wheel and trackpad input to page listeners and inner scrollers, pinned $pinned', (tester) async {
      core.newCanvas();
      core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
      const rect = [200.0, 100.0, 480.0, 400.0];
      final id = core.addVisual(name: '', code: 'trusted', rect: rect);
      if (pinned) expect(core.pinEmbed(id: id, shown: rect), isTrue);
      final pages = await _open(tester, 0);
      final box = find.byType(VisualBox);
      tester.widget<VisualBox>(box).windows.use(id);
      await frames(tester);
      final at = tester.getTopLeft(box) + const Offset(72, 90);
      for (final control in [false, true]) {
        if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: const Offset(0, 40)));
        if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }
      final pad = TestPointer(9, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pad.panZoomStart(at));
      await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -20)));
      await tester.sendEventToBinding(pad.panZoomEnd());
      await frames(tester);
      final wheels = pages.single.wheels;
      expect(wheels.map((e) => e['dy']), [-40, -40, -20]);
      expect(wheels[0]['held'], isNot(wheels[1]['held']));
      expect(wheels.first, allOf(containsPair('x', 72), containsPair('y', 90)));
      expect(tester.getTopLeft(box) + const Offset(72, 90), at);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);

    for (final end in [0.0, 80.0]) {
      testWidgets('first scroll measures, then respects both edges, pinned $pinned end $end', (tester) async {
        core.newCanvas();
        core.FrameOut frame() => core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
        frame();
        const rect = [200.0, 100.0, 480.0, 400.0];
        final id = core.addVisual(name: '', code: 'trusted', rect: rect);
        if (pinned) expect(core.pinEmbed(id: id, shown: rect), isTrue);
        final marker = core.addVisual(name: '', code: '', rect: [850, 180, 340, 200]);
        expect(core.pinEmbed(id: marker, shown: [850, 180, 340, 200]), isTrue);
        final pages = await _open(tester, end, fingerToPan: true);
        final box = find.byWidgetPredicate((w) => w is VisualBox && w.id == id);
        final windows = tester.widget<VisualBox>(box).windows;
        double width() => frame().pinnedEmbeds.firstWhere((e) => e.id == marker).rect[2];
        var tick = Duration.zero;
        Future<void> wheel(double dy, {Offset? at, int gap = 700}) async {
          tick += Duration(milliseconds: gap);
          await tester.sendEventToBinding(
            PointerScrollEvent(position: at ?? tester.getCenter(box), timeStamp: tick, scrollDelta: Offset(0, dy)),
          );
          await frames(tester, 7);
        }

        final original = width();
        await wheel(40);
        expect(width(), pinned ? lessThan(original) : equals(original));
        if (!pinned && end > 0) {
          expect(pages.single.top, 40);
          await frames(tester, 16);
          await wheel(-40);
          await frames(tester, 16);
        }
        expect(pages.last.disposed, isTrue);
        expect(windows.id, isNull);
        expect(core.visual(id: id), ('trusted', 0, 1));
        expect(
          (pinned ? frame().pinnedEmbeds.firstWhere((e) => e.id == id).assetId : frame().floatingEmbeds.single.assetId),
          0,
        );
        final edge = tester.getTopLeft(box) + const Offset(0, 55);
        await wheel(1, at: edge - const Offset(2, 0));
        await wheel(1, at: edge + const Offset(2, 0), gap: 100);
        expect(windows.id, isNull);
        final before = width();
        await wheel(40);
        if (end == 0) {
          expect(width(), pinned ? lessThan(before) : equals(before));
          expect(pages, hasLength(1));
        } else {
          expect(width(), before);
          expect(pages.last.top, 40);
          expect(windows.id, id);
          await frames(tester, 16);
          expect(windows.id, isNull);
          expect(pages.last.disposed, isTrue);
          await windows.rest();
          windows.use(id);
          await frames(tester);
          expect(pages.last.top, 40);
          await windows.rest();
          await frames(tester);
          await wheel(40);
          expect(pages.last.top, 80);
          await wheel(40);
          expect(width(), before);
          expect(pages.last.top, 80);
          await frames(tester, 22);
          final count = pages.length;
          await wheel(40);
          expect(width(), before);
          expect(pages, hasLength(count));
          await wheel(-20, at: tester.getCenter(box) + const Offset(0, 3));
          expect(pages.last.top, 60);
          await tester.tapAt(tester.getCenter(box));
          await frames(tester, 23);
          expect(windows.id, id);
          await wheel(25);
          expect(pages.last.wheels.single['dy'], -25);
          expect(pages.last.top, 60);
          await windows.rest();
          await frames(tester);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await wheel(20);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          expect(windows.id, isNull);
          final pad = TestPointer(9, PointerDeviceKind.trackpad);
          final at = tester.getCenter(box);
          await tester.sendEventToBinding(pad.panZoomStart(at));
          await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -12)));
          await tester.sendEventToBinding(pad.panZoomEnd());
          await frames(tester);
          expect(pages.last.top, closeTo((60 + 12 / tester.widget<VisualBox>(box).zoom).clamp(0, end), .01));
          await frames(tester, 20);
          final finger = await tester.startGesture(tester.getCenter(box));
          await finger.moveBy(const Offset(0, 24));
          await frames(tester, 25);
          expect(windows.id, id, reason: 'keep running while the finger is down');
          await finger.up();
          await frames(tester, 22);
          expect(windows.id, isNull);
          expect(pages.last.top, lessThan(60));
        }
        await tester.pumpWidget(const SizedBox());
      }, skip: !Platform.isLinux);
    }
  }
}
