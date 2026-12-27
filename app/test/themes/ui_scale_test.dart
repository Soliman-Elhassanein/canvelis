import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/brush_cursor.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';
import '../support/settings.dart';

Future<void> _onLinux(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

Future<void> _writeBlankCanvas(String path) async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
  final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
  await File(path).writeAsBytes(bytes, flush: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory folder;
  late Directory settingsDir;
  late Directory cacheDir;
  late Directory journalDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-ui-scale-');
    folder = Directory('${root.path}/canvases')..createSync();
    settingsDir = Directory('${root.path}/settings')..createSync();
    cacheDir = Directory('${root.path}/cache')..createSync();
    journalDir = Directory('${root.path}/journal')..createSync();
    addTearDown(() async {
      if (root.existsSync()) await root.delete(recursive: true);
    });
  });

  test('uiScale normalizes to 5% steps, clamps range, and persists through SettingsStore', () async {
    expect(const DeviceSettings().uiScale, 1.0);
    expect(normalizeUiScale(0.2), 0.50);
    expect(normalizeUiScale(0.54), 0.55);
    expect(normalizeUiScale(0.77), 0.75);
    expect(normalizeUiScale(0.78), 0.8);
    expect(normalizeUiScale(1.23), 1.25);
    expect(normalizeUiScale(2.5), 1.5);
    expect(normalizeUiScale(double.nan), 1.0);
    expect(normalizeUiScale(double.infinity), 1.0);

    expect(parseUiScale(null), 1.0);
    expect(parseUiScale('1.25'), 1.0);
    expect(parseUiScale(1.25), 1.25);
    expect(parseUiScale(9.0), 1.5);

    final store = SettingsStore(directory: settingsDir.path);
    await store.save(const DeviceSettings().copyWith(uiScale: 1.25));
    expect((await store.load()).uiScale, 1.25);

    File(store.path!).writeAsStringSync(jsonEncode({'uiScale': 'huge'}), flush: true);
    expect((await store.load()).uiScale, 1.0);
  });

  test('effectiveUiScale caps narrow phones cleanly while keeping tablet and desktop full range', () {
    expect(effectiveUiScale(1.5, 1440, 900), 1.5);
    expect(effectiveUiScale(1.5, 820, 1180), 1.5);
    expect(effectiveUiScale(1.5, 375, 740), 1.25);
    expect(effectiveUiScale(1.5, 740, 375), 1.25);
    expect(effectiveUiScale(1.25, 375, 740), 1.25);
    expect(effectiveUiScale(1.0, 375, 740), 1.0);
    expect(effectiveUiScale(0.75, 375, 740), 0.75);
  });

  testWidgets('AppScaleWrapper hit-tests corners cleanly at 0.75x and 1.50x', (tester) async {
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(1600, 1200);
    addTearDown(tester.view.reset);

    var topLeftHits = 0;
    var bottomRightHits = 0;
    Size? innerSize;
    double? innerDpr;
    double? activeScale;

    Widget buildWrapped(double scale) => MediaQuery(
          data: const MediaQueryData(size: Size(800, 600), devicePixelRatio: 2.0),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: AppScaleWrapper(
              scale: scale,
              child: Builder(
                builder: (context) {
                  innerSize = MediaQuery.sizeOf(context);
                  innerDpr = MediaQuery.devicePixelRatioOf(context);
                  activeScale = AppScale.of(context);
                  return Stack(
                    children: [
                      Positioned(
                        left: 0,
                        top: 0,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => topLeftHits++,
                          child: const SizedBox(width: 48, height: 48),
                        ),
                      ),
                      Positioned(
                        right: 0,
                        bottom: 0,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => bottomRightHits++,
                          child: const SizedBox(width: 48, height: 48),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );

    await tester.pumpWidget(buildWrapped(0.75));
    expect(activeScale, 0.75);
    expect(innerSize!.width, closeTo(800 / 0.75, 0.01));
    expect(innerSize!.height, closeTo(600 / 0.75, 0.01));
    expect(innerDpr, closeTo(1.5, 0.01));

    await tester.tapAt(const Offset(12, 12));
    await tester.tapAt(const Offset(790, 590));
    expect(topLeftHits, 1);
    expect(bottomRightHits, 1);

    await tester.pumpWidget(buildWrapped(1.50));
    expect(activeScale, 1.50);
    expect(innerSize!.width, closeTo(800 / 1.5, 0.01));
    expect(innerSize!.height, closeTo(600 / 1.5, 0.01));
    expect(innerDpr, closeTo(3.0, 0.01));

    await tester.tapAt(const Offset(790, 590));
    expect(bottomRightHits, 2);
  });

  testWidgets('App size slider defers commit while dragging, resets cleanly, and shows phone cap', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(900, 760);
    addTearDown(tester.view.reset);

    final saves = <double>[];
    var current = const DeviceSettings();

    await tester.pumpWidget(
      MaterialApp(
        theme: CanvelisTheme.light(),
        home: Scaffold(
          body: SettingsSheetContent(
            initialSettings: current,
            viewportWidth: 900,
            onSettingsChanged: (updated) async {
              saves.add(updated.uiScale);
              current = updated;
              return updated;
            },
            onPickFolder: () async => null,
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings-ui-scale-readout')), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);

    final sliderFinder = find.byKey(const ValueKey('settings-ui-scale-slider'));
    await tester.ensureVisible(sliderFinder);
    final box = tester.getRect(sliderFinder);
    final gesture = await tester.startGesture(box.center);
    await tester.pump();
    await gesture.moveTo(Offset(box.right - 20, box.center.dy));
    await tester.pump();
    expect(saves, isEmpty);
    expect(find.text('100%'), findsNothing);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(saves.length, 1);
    expect(saves.single, greaterThan(1.0));

    await tester.tap(find.byKey(const ValueKey('settings-ui-scale-reset')));
    await tester.pumpAndSettle();
    expect(saves.last, 1.0);
    expect(find.text('100%'), findsOneWidget);

    tester.view.physicalSize = const Size(375, 740);
    await tester.pumpWidget(
      MaterialApp(
        theme: CanvelisTheme.light(),
        home: Scaffold(
          body: SettingsSheetContent(
            key: const ValueKey('phone-settings-sheet'),
            initialSettings: const DeviceSettings(uiScale: 1.50),
            viewportWidth: 375,
            onSettingsChanged: (updated) async => updated,
            onPickFolder: () async => null,
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    expect(find.text('150% (max 125% here)'), findsOneWidget);
  });

  testWidgets('CanvelisApp renders Desk, Settings, and Canvas cleanly across sizes, themes, and scales', (tester) => _onLinux(() async {
    final canvasPath = '${folder.path}/Scaled Canvas.cnvl';
    await tester.runAsync(() => _writeBlankCanvas(canvasPath));

    final cases = <(Size, double, ThemeChoice, double, double)>[
      (const Size(375, 740), 1.0, ThemeChoice.light, 0.50, 0.50),
      (const Size(820, 1180), 1.0, ThemeChoice.dark, 0.50, 0.50),
      (const Size(1280, 800), 1.0, ThemeChoice.light, 0.50, 0.50),
      (const Size(375, 740), 1.0, ThemeChoice.light, 0.75, 0.75),
      (const Size(375, 740), 1.0, ThemeChoice.dark, 1.50, 1.25),
      (const Size(820, 1180), 1.0, ThemeChoice.light, 1.25, 1.25),
      (const Size(820, 1180), 1.0, ThemeChoice.dark, 1.50, 1.50),
      (const Size(1440, 900), 1.0, ThemeChoice.light, 0.75, 0.75),
      (const Size(1440, 900), 2.0, ThemeChoice.dark, 1.50, 1.50),
    ];

    addTearDown(tester.view.reset);

    for (final (size, dpr, themeChoice, requestedScale, expectedEffective) in cases) {
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = size * dpr;

      final store = SettingsStore(directory: settingsDir.path);
      final initial = DeviceSettings(
        canvasFolder: folder.path,
        themeChoice: themeChoice,
        uiScale: requestedScale,
        penPopupShown: true,
        seenHints: const {'inkRing', 'pinchExit', 'penMenuHint', 'highlighterMenuHint'},
      );
      await tester.runAsync(() => store.save(initial));

      await tester.pumpWidget(
        CanvelisApp(
          initialSettings: initial,
          settingsStore: store,
          previewCache: PreviewCache(cacheDirectory: cacheDir.path),
          journalDirectory: journalDir.path,
          inkLayer: false,
        ),
      );
      await pumpUntilFound(tester, find.byType(CanvasesScreen));
      expect(tester.takeException(), isNull);

      final ctx = tester.element(find.byType(CanvasesScreen));
      expect(AppScale.of(ctx), expectedEffective);
      expect(MediaQuery.sizeOf(ctx).width, closeTo(size.width / expectedEffective, 0.05));

      if (requestedScale == 0.50) {
        await tester.tap(find.byTooltip('Settings'));
        final slider = find.byKey(const ValueKey('settings-ui-scale-slider'));
        await pumpUntilFound(tester, slider);
        expect(tester.widget<Slider>(slider).divisions, 20);
        expect(find.text('50%'), findsOneWidget);
        expect(tester.getRect(slider).intersect(Offset.zero & size), tester.getRect(slider));
        await tester.tap(find.byTooltip('Close'));
        await pumpUntilGone(tester, slider);
      }

      if (size.width == 375 && (requestedScale - 1.50).abs() < 1e-4) {
        await tester.tap(find.byTooltip('Settings'));
        await pumpUntilFound(tester, find.text('General'));
        await tester.tap(find.text('General'));
        await pumpUntilFound(tester, find.byKey(const ValueKey('settings-ui-scale-slider')));
        expect(find.text('150% (max 125% here)'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byTooltip('Back'));
        await pumpUntilFound(tester, find.byTooltip('Close'));
        await tester.tap(find.byTooltip('Close'));
        await pumpUntilFound(tester, find.byType(CanvasesScreen));
        expect(tester.takeException(), isNull);
      }

      await pumpUntilFound(tester, find.text('All canvases'));
      await pumpUntilGone(tester, find.byType(CircularProgressIndicator));
      final desk = find.descendant(of: find.byKey(const ValueKey('desk')), matching: find.byType(Scrollable)).first;
      final position = tester.state<ScrollableState>(desk).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pump();
      await pumpUntilFound(tester, find.text('Scaled Canvas'));
      await tester.ensureVisible(find.text('Scaled Canvas'));
      await tester.pump();
      await tester.tap(find.text('Scaled Canvas'));
      await pumpUntilFound(tester, find.byType(CanvasScreen));
      expect(tester.takeException(), isNull);

      final hover = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await hover.addPointer(location: size.center(Offset.zero));
      await tester.pump(const Duration(milliseconds: 20));
      await hover.moveTo(size.center(Offset.zero) + const Offset(20, 20));
      await tester.pump(const Duration(milliseconds: 20));

      if ((expectedEffective - 1.50).abs() < 1e-4 && dpr == 2.0) {
        final brushCursors = tester
            .widgetList<MouseRegion>(find.byType(MouseRegion))
            .map((r) => r.cursor)
            .whereType<CanvasImageCursor>()
            .toList();
        expect(brushCursors, isNotEmpty);
        final cursor = brushCursors.last;
        expect(cursor.scale, 2);
        expect(cursor.diameter, 4.5);

        final overlayFinder = find.byKey(const ValueKey('brush-cursor-overlay'));
        if (overlayFinder.evaluate().isNotEmpty) {
          final overlay = tester.widget<BrushCursorOverlay>(overlayFinder);
          expect(overlay.diameter, 3.0);
        }
      }

      await hover.removePointer();
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  }));

  testWidgets('Changing App size in CanvelisApp Settings scales live chrome and persists', (tester) => _onLinux(() async {
    addTearDown(tester.view.reset);

    for (final viewport in const [Size(1200, 800), Size(820, 1180)]) {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = viewport;

      final store = SettingsStore(directory: settingsDir.path);
      final seeded = const DeviceSettings(uiScale: 1.0).copyWith(
        canvasFolder: folder.path,
        penPopupShown: true,
        seenHints: const {'inkRing', 'pinchExit', 'penMenuHint', 'highlighterMenuHint'},
      );
      await tester.runAsync(() => store.save(seeded));

      await tester.pumpWidget(
        CanvelisApp(
          initialSettings: seeded,
          settingsStore: store,
          previewCache: PreviewCache(cacheDirectory: cacheDir.path),
          journalDirectory: journalDir.path,
          inkLayer: false,
        ),
      );
      await pumpUntilFound(tester, find.byType(CanvasesScreen));

      await tester.tap(find.byTooltip('Settings'));
      await pumpUntilFound(tester, find.byKey(const ValueKey('settings-ui-scale-slider')));

      final sliderFinder = find.byKey(const ValueKey('settings-ui-scale-slider'));
      await tester.ensureVisible(sliderFinder);
      final rect = tester.getRect(sliderFinder);
      await tester.tapAt(Offset(rect.right - 8, rect.center.dy));
      double scale() => AppScale.of(tester.element(find.byType(CanvasesScreen)));
      await pumpUntil(tester, () => scale() > 1);
      expect(tester.takeException(), isNull);

      expect((await loadSettings(tester, store)).uiScale, greaterThan(1.0));

      final resetFinder = find.byKey(const ValueKey('settings-ui-scale-reset'));
      await tester.ensureVisible(resetFinder);
      await tester.tap(resetFinder);
      await pumpUntil(tester, () => scale() == 1);
      expect(tester.takeException(), isNull);

      expect((await loadSettings(tester, store)).uiScale, 1.0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  }));

  testWidgets('a setting still being saved is kept when a canvas is opened', (tester) => _onLinux(() async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1200, 800);
    await tester.runAsync(() => _writeBlankCanvas('${folder.path}/Scaled Canvas.cnvl'));
    final store = _HeldStore(directory: settingsDir.path);
    await tester.pumpWidget(CanvelisApp(
      initialSettings: DeviceSettings(
        canvasFolder: folder.path,
        penPopupShown: true,
        seenHints: const {'inkRing', 'pinchExit', 'penMenuHint', 'highlighterMenuHint'},
      ),
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: cacheDir.path),
      journalDirectory: journalDir.path,
      inkLayer: false,
    ));
    await pumpUntilFound(tester, find.text('Scaled Canvas'));
    await tester.tap(find.byTooltip('Settings'));
    final slider = find.byKey(const ValueKey('settings-ui-scale-slider'));
    await pumpUntilFound(tester, slider);
    await tester.ensureVisible(slider);
    await tester.tapAt(tester.getRect(slider).centerRight - const Offset(8, 0));
    await tester.pump();
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, slider);
    await tester.tap(find.text('Scaled Canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    store.release.complete();
    await pumpUntil(tester, () => store.saved.length == 2);
    expect(store.saved.last.recent, isNotEmpty);
    expect(store.saved.last.uiScale, 1.5);
    await tester.pumpWidget(const SizedBox.shrink());
  }));
}

class _HeldStore extends SettingsStore {
  _HeldStore({super.directory});

  final release = Completer<void>();
  final saved = <DeviceSettings>[];

  @override
  Future<void> save(DeviceSettings settings) async {
    await release.future;
    saved.add(settings);
  }
}
