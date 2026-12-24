import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/pages_panel.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/zoom_route.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/settings.dart';

Future<void> _writeCanvas(String path) async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
  core.pointerDown(id: BigInt.one, x: 180, y: 240, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: 600, y: 520, tUs: BigInt.from(1000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
  await File(path).writeAsBytes(await core.saveDocument(canvasId: LocalStore.newCanvasId()), flush: true);
}

Future<void> _pumpUntil(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 150 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump(ZoomSwitcher.duration);
}

final _anySheet = find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
    (w.key! as ValueKey<String>).value.startsWith('desk-sheet-'));

Future<void> _pumpIo(WidgetTester tester, [int rounds = 40]) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump(ZoomSwitcher.duration);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory folder;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-desk-');
    folder = Directory('${root.path}/Canvases')..createSync();
    addTearDown(() => root.delete(recursive: true));
  });

  Future<void> openDesk(WidgetTester tester, Size size, DeviceSettings settings) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final store = SettingsStore(directory: '${root.path}/settings');
    await tester.runAsync(() => store.save(settings));
    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
      journalDirectory: '${root.path}/journal',
      inkLayer: false,
    ));
    await _pumpIo(tester);
  }

  testWidgets('the Desk shows 2 columns at 375 px, 3+ at 820 px and 5+ at 1440 px', (tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 12; i++) {
        await _writeCanvas('${folder.path}/Canvas $i.cnvl');
      }
    });
    for (final (size, minColumns, maxColumns) in [
      (const Size(375, 740), 2, 2),
      (const Size(820, 1180), 3, 99),
      (const Size(1440, 900), 5, 99),
    ]) {
      await openDesk(tester, size, DeviceSettings(canvasFolder: folder.path));
      await _pumpUntil(tester, _anySheet);
      final sheets = _anySheet;
      expect(sheets, findsWidgets);
      final firstTop = tester.getRect(sheets.first).top;
      final columns = sheets.evaluate()
          .where((e) => (tester.getRect(find.byWidget(e.widget)).top - firstTop).abs() < 1)
          .length;
      expect(columns, inInclusiveRange(minColumns, maxColumns), reason: 'columns at $size');
      for (final e in sheets.evaluate()) {
        final rect = tester.getRect(find.byWidget(e.widget));
        expect(rect.right, lessThanOrEqualTo(size.width), reason: 'no horizontal scroll at $size');
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('folder cards preview up to three direct canvases and count visible contents', (tester) async {
    final notes = Directory('${folder.path}/Notes')..createSync();
    Directory('${folder.path}/Empty').createSync();
    Directory('${notes.path}/Nested').createSync();
    Directory('${notes.path}/.hidden').createSync();
    Link('${notes.path}/Outside.cnvl').createSync('${root.path}/Outside.cnvl');
    await tester.runAsync(() async {
      for (var i = 0; i < 4; i++) {
        await _writeCanvas('${notes.path}/Canvas $i.cnvl');
      }
      await _writeCanvas('${root.path}/Outside.cnvl');
      await _writeCanvas('${notes.path}/.hidden/Secret.cnvl');
    });

    for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1440, 900)]) {
      await openDesk(tester, size, DeviceSettings(canvasFolder: folder.path));
      final card = find.byKey(const ValueKey('desk-folder-Notes'));
      final count = find.descendant(of: card, matching: find.text('4 canvases · 1 folder'));
      await _pumpUntil(tester, count);
      expect(count, findsOneWidget);
      expect(find.descendant(of: card, matching: find.byType(Image)), findsNWidgets(3));
      final empty = find.byKey(const ValueKey('desk-folder-Empty'));
      expect(find.descendant(of: empty, matching: find.text('Empty folder')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('Recent lists existing canvases, newest first, and skips missing ones', (tester) async {
    await tester.runAsync(() async {
      await _writeCanvas('${folder.path}/Alpha.cnvl');
      await _writeCanvas('${folder.path}/Beta.cnvl');
    });
    await openDesk(tester, const Size(1440, 900), DeviceSettings(
      canvasFolder: folder.path,
      recent: const [
        RecentCanvas(id: 'b', path: 'Beta.cnvl'),
        RecentCanvas(id: 'gone', path: 'Gone.cnvl'),
        RecentCanvas(id: 'a', path: 'Alpha.cnvl'),
      ],
    ));
    final row = find.byKey(const ValueKey('desk-recent-row'));
    expect(row, findsOneWidget);
    final beta = tester.getRect(find.descendant(of: row, matching: find.text('Beta')));
    final alpha = tester.getRect(find.descendant(of: row, matching: find.text('Alpha')));
    expect(beta.left, lessThan(alpha.left));
    expect(find.descendant(of: row, matching: find.text('Gone')), findsNothing);
  });

  testWidgets('opening a canvas puts it at the front of Recent', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
    await tester.runAsync(() => _writeCanvas('${folder.path}/Gamma.cnvl'));
    late DeviceSettings saved;
    final store = SettingsStore(directory: '${root.path}/settings');
    final settings = DeviceSettings(canvasFolder: folder.path);
    await tester.runAsync(() => store.save(settings));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
      journalDirectory: '${root.path}/journal',
      inkLayer: false,
    ));
    await _pumpUntil(tester, find.text('Gamma'));
    await tester.tap(find.text('Gamma').last);
    await _pumpUntil(tester, find.byType(CanvasScreen));
    await _pumpIo(tester);
    expect(find.byType(CanvasScreen), findsOneWidget);
    saved = await loadSettings(tester, store);
    expect(saved.recent.first.path, 'Gamma.cnvl');
    await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  Future<List<int>> openCanvas(WidgetTester tester, {required bool infiniteZoom}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(tester.view.reset);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.newConfiguredCanvas(config: core.NewCanvasConfig(
      spaceKind: core.SpaceKind.infinite,
      pageWidthMm: 210,
      pageHeightMm: 297,
      infiniteZoom: infiniteZoom,
      defaultPaper: PaperPalette.defaultPaperSpec,
      cover: const core.CoverSpecOut(hasCover: false, showTitle: false),
      assets: const [],
    ));
    final backs = <int>[];
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
        onBack: () => backs.add(1),
      ),
    ));
    await tester.pump();
    core.zoomAt(x: 590, y: 410, factor: 1e-9);
    await tester.pump();
    return backs;
  }

  Future<void> pinch(WidgetTester tester, double shrinkEach) async {
    final a = await tester.startGesture(const Offset(390, 410), kind: PointerDeviceKind.touch, pointer: 21);
    final b = await tester.startGesture(const Offset(790, 410), kind: PointerDeviceKind.touch, pointer: 22);
    await tester.pump();
    for (var i = 0; i < 6; i++) {
      await a.moveBy(Offset(shrinkEach / 6, 0));
      await b.moveBy(Offset(-shrinkEach / 6, 0));
      await tester.pump();
    }
    expect(find.byKey(const ValueKey('pinch-exit-indicator')), shrinkEach * 2 > 4 ? findsOneWidget : findsNothing);
    await a.up();
    await b.up();
    await tester.pump();
    await tester.pump();
  }

  testWidgets('pinching out past the lowest zoom fills the circle; letting go when full leaves', (tester) async {
    final backs = await openCanvas(tester, infiniteZoom: false);
    expect(core.zoomGauge().atMin, isTrue);
    await pinch(tester, 47.5);
    expect(backs, isEmpty, reason: '95 px of travel is not enough');
    await pinch(tester, 49);
    expect(backs, [1], reason: '98 px of travel leaves');
    expect(PullToAddPageIndicator.triggerThresholdPx, 96);
  });

  testWidgets('with Infinite zoom on there is no pinch exit', (tester) async {
    final backs = await openCanvas(tester, infiniteZoom: true);
    final a = await tester.startGesture(const Offset(390, 410), kind: PointerDeviceKind.touch, pointer: 31);
    final b = await tester.startGesture(const Offset(790, 410), kind: PointerDeviceKind.touch, pointer: 32);
    for (var i = 0; i < 6; i++) {
      await a.moveBy(const Offset(25, 0));
      await b.moveBy(const Offset(-25, 0));
      await tester.pump();
    }
    expect(find.byKey(const ValueKey('pinch-exit-indicator')), findsNothing);
    await a.up();
    await b.up();
    await tester.pump();
    expect(backs, isEmpty);
    unawaited(Future<void>.value());
  });
}
