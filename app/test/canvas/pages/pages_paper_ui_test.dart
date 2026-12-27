import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/input.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/paper_cover_controls.dart';
import 'package:canvelis/canvas/render/paper_painter.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' as rust_scene;
import 'package:canvelis/src/rust/stroke.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/screens/canvas_dock.dart';

import '../../support/app_folders.dart';
import '../../support/pictures.dart';
import '../../support/pump.dart';

class _TestSink implements InputSink {
  int panCount = 0;

  @override
  void cancel() {}

  @override
  void down(InputSample sample) {}

  @override
  void finish() {}

  @override
  void move(InputSample sample) {}

  @override
  void pan(double dx, double dy) => panCount++;

  @override
  void up(InputSample sample) {}

  @override
  void zoom(double x, double y, double factor) {}
}

Mesh _rectMesh(double left, double top, double right, double bottom) => Mesh(
  vertices: Float32List.fromList([
    left, top, right, top, left, bottom,
    right, top, right, bottom, left, bottom,
  ]),
  indices: Uint32List.fromList([0, 1, 2, 3, 4, 5]),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

rust_scene.StyleRun _styleRun(
  int color, {
  bool highlighter = false,
  double left = 0,
  double top = 0,
  double right = 128,
  double bottom = 96,
}) => rust_scene.StyleRun(
  color: color,
  isHighlighter: highlighter,
  indexStart: 0,
  indexCount: 6,
  outlineStart: 0,
  outlineCount: 0,
  outlinePointStart: 0,
  bounds: Float32List.fromList([left, top, right, bottom]),
);

Future<ByteData> _rasterize(int w, int h, void Function(ui.Canvas) draw) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble())));
  final picture = recorder.endRecording();
  final image = await picture.toImage(w, h);
  final data = (await image.toByteData())!;
  image.dispose();
  picture.dispose();
  return data;
}

int _rgbAt(ByteData data, int width, int x, int y) {
  final i = (y * width + x) * 4;
  return (data.getUint8(i) << 16) | (data.getUint8(i + 1) << 8) | data.getUint8(i + 2);
}

Future<T> _onLinux<T>(Future<T> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    return await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

Future<void> _pumpFrames(WidgetTester tester, [int count = 4]) async {
  for (var i = 0; i < count; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _closeCanvas(WidgetTester tester) async {
  final autosave = tester.widget<CanvasScreen>(find.byType(CanvasScreen)).autosave!;
  await tester.runAsync(autosave.flush);
  expect(autosave.dirty, isFalse);
  await tester.pumpWidget(const SizedBox.shrink());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final folders = useAppFolders();

  test('CanvasSetupDefaults persists in SettingsStore and clamps invalid JSON values', () async {
    final store = SettingsStore(directory: folders.settings.path);
    final initial = await store.load();
    expect(initial.setupDefaults.spaceKind, core.SpaceKind.pages);
    expect(initial.setupDefaults.pagePreset, PageSizePreset.a4);
    expect(initial.setupDefaults.landscape, isFalse);
    expect(initial.setupDefaults.paperPattern, core.PaperPattern.blank);
    expect(initial.setupDefaults.paperColor, 0xFFFFFFFF);
    expect(initial.setupDefaults.coverDesignId, isNull);
    expect(initial.setupDefaults.infiniteZoom, isFalse);

    final updatedDefaults = initial.setupDefaults.copyWith(
      spaceKind: core.SpaceKind.pages,
      pagePreset: PageSizePreset.a3,
      landscape: true,
      paperPattern: core.PaperPattern.customPattern,
      paperColor: 0xFF23262E,
      customBasePattern: core.PaperPattern.dotted,
      customSpacingMm: 12.5,
      customMarginEnabled: true,
      customMarginMm: 35.0,
      customLineColor: 0xFF6366F1,
      coverDesignId: 3,
      coverShowTitle: false,
      infiniteZoom: true,
    );
    await store.save(initial.copyWith(setupDefaults: updatedDefaults, paperColors: const [0xff112233]));

    final reloaded = await SettingsStore(directory: folders.settings.path).load();
    expect(reloaded.setupDefaults, updatedDefaults);
    expect(reloaded.paperColors, [0xff112233]);
    expect(DrawingPresets.pen.colors.any((c) => c.$1 == 'White' && c.$2 == DrawingPresets.whiteInk), isTrue);

    expect(CanvasSetupDefaults.fromJson({'paperColor': 0xFF112233}).paperColor, 0xFF112233);
    final parsedBad = CanvasSetupDefaults.fromJson({
      'spaceKind': 'unknown',
      'pagePreset': 'poster99',
      'customWidthMm': -20,
      'customHeightMm': 99999,
      'paperPattern': 'customImage',
      'paperColor': 0x00112233,
      'customBasePattern': 'music',
      'customSpacingMm': 100.0,
      'customMarginMm': 1.0,
      'coverDesignId': 99,
    });
    expect(parsedBad.spaceKind, core.SpaceKind.pages);
    expect(parsedBad.pagePreset, PageSizePreset.a4);
    expect(parsedBad.customWidthMm, 50.0);
    expect(parsedBad.customHeightMm, 2000.0);
    expect(parsedBad.paperPattern, core.PaperPattern.blank);
    expect(parsedBad.paperColor, 0xFFFFFFFF);
    expect(parsedBad.customBasePattern, core.PaperPattern.grid);
    expect(parsedBad.customSpacingMm, 25.0);
    expect(parsedBad.customMarginMm, 10.0);
    expect(parsedBad.coverDesignId, isNull);
  });

  test('CanvasInput fires onPanEnd and onPanCancel only for active pointer pans, never wheel', () {
    var ended = 0;
    var cancelled = 0;
    final sink = _TestSink();
    final input = CanvasInput(
      sink,
      onPanEnd: () => ended++,
      onPanCancel: () => cancelled++,
    );

    input.consume(const InputSample(id: 1, kind: InputKind.wheel, scrollDy: -120, timeUs: 100));
    expect((ended, cancelled, sink.panCount), (0, 0, 0));

    input.consume(const InputSample(id: 2, kind: InputKind.down, pointer: 1, device: InputDevice.mouse, middleButton: true, x: 100, y: 200, timeUs: 200));
    input.consume(const InputSample(id: 3, kind: InputKind.move, pointer: 1, device: InputDevice.mouse, middleButton: true, x: 100, y: 120, timeUs: 300));
    input.consume(const InputSample(id: 4, kind: InputKind.up, pointer: 1, device: InputDevice.mouse, middleButton: true, x: 100, y: 120, timeUs: 400));
    expect((ended, cancelled, sink.panCount), (1, 0, 1));

    input.consume(const InputSample(id: 5, kind: InputKind.down, pointer: 10, device: InputDevice.touch, x: 50, y: 100, timeUs: 500));
    input.consume(const InputSample(id: 6, kind: InputKind.down, pointer: 11, device: InputDevice.touch, x: 90, y: 100, timeUs: 510));
    input.consume(const InputSample(id: 7, kind: InputKind.move, pointer: 10, device: InputDevice.touch, x: 50, y: 60, timeUs: 520));
    input.consume(const InputSample(id: 8, kind: InputKind.down, pointer: 20, device: InputDevice.pen, x: 60, y: 60, timeUs: 530));
    input.consume(const InputSample(id: 9, kind: InputKind.up, pointer: 20, device: InputDevice.pen, x: 60, y: 60, timeUs: 540));
    expect((ended, cancelled), (1, 1));

    input.lockPan = true;
    input.consume(const InputSample(id: 10, kind: InputKind.down, pointer: 1, device: InputDevice.mouse, middleButton: true, x: 100, y: 200, timeUs: 1000000));
    input.consume(const InputSample(id: 11, kind: InputKind.move, pointer: 1, device: InputDevice.mouse, middleButton: true, x: 100, y: 100, timeUs: 1001000));
    input.consume(const InputSample(id: 12, kind: InputKind.up, pointer: 1, device: InputDevice.mouse, middleButton: true, x: 100, y: 100, timeUs: 1002000));
    expect((ended, cancelled), (1, 1));
  });

  test('3-pass paged renderer paints faint border overflow without cross-page bleed and legible dark-paper ink', () async {
    final pictures = FlutterPresenter()
      ..viewport = const ui.Size(128, 96)
      ..pageWidthMm = 210.0
      ..pageHeightMm = 297.0;
    addTearDown(pictures.dispose);

    final overflowMesh = _rectMesh(30, 30, 90, 50);
    final frame = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: const [],
      activeMesh: _rectMesh(0, 0, 0, 0),
      spaceKind: core.SpaceKind.pages,
      pages: [
        core.PageFrameOut(
          pinnedEmbeds: const [],
          pageId: BigInt.one,
          pageNumber: 1,
          rectScreen: Float32List.fromList([16, 12, 56, 80]),
          paper: PaperPalette.defaultPaperSpec,
          tiles: [
            rust_scene.VisibleTile(
              id: BigInt.from(1001),
              transform: const rust_scene.Transform(scale: 1, translateX: 0, translateY: 0),
              changedMesh: overflowMesh,
              changedStyles: [_styleRun(DrawingPresets.darkInk)],
              bounds: Float32List.fromList([30, 30, 90, 50]),
            ),
          ],
          activeMesh: Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0)),
          hasOverflow: true,
        ),
        core.PageFrameOut(
          pinnedEmbeds: const [],
          pageId: BigInt.two,
          pageNumber: 2,
          rectScreen: Float32List.fromList([68, 12, 108, 80]),
          paper: PaperPalette.defaultPaperSpec,
          tiles: const [],
          activeMesh: Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0)),
          hasOverflow: false,
        ),
      ],
      activePageIndex: 0,
      pageCount: 2,
    );

    pictures.update(frame);
    final data = await _rasterize(128, 96, (canvas) => pictures.paint(canvas, frame));
    expect(_rgbAt(data, 128, 40, 40), DrawingPresets.darkInk & 0xFFFFFF, reason: 'interior ink 100%');
    final gapPixel = _rgbAt(data, 128, 62, 40);
    final deskPixel = BrandTokens.light.desk.toARGB32() & 0xFFFFFF;
    expect(gapPixel, isNot(deskPixel), reason: 'overflow shows in desk gap');
    expect(gapPixel & 0xFF, greaterThan(0x60), reason: 'overflow is faded rather than full dark ink');
    expect(gapPixel & 0xFF, lessThan(deskPixel & 0xFF), reason: 'overflow darkens desk backdrop');
    expect(_rgbAt(data, 128, 80, 40), 0xFFFFFF, reason: 'neighboring sheet stays clean');

    final darkPictures = FlutterPresenter()..viewport = const ui.Size(96, 96);
    addTearDown(darkPictures.dispose);
    const darkSpec = core.PaperSpecOut(
      pattern: core.PaperPattern.blank,
      paperColor: 0xFF23262E,
      basePattern: core.PaperPattern.grid,
      spacingMm: 8.0,
      marginEnabled: false,
      marginMm: 25.0,
      lineColor: 0xFFCBD5E1,
      imageCoverFit: false,
    );
    final darkFrame = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: const [],
      activeMesh: Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0)),
      spaceKind: core.SpaceKind.pages,
      pages: [
        core.PageFrameOut(
          pinnedEmbeds: const [],
          pageId: BigInt.one,
          pageNumber: 1,
          rectScreen: Float32List.fromList([0, 0, 96, 96]),
          paper: darkSpec,
          tiles: [
            rust_scene.VisibleTile(
              id: BigInt.from(2001),
              transform: const rust_scene.Transform(scale: 1, translateX: 0, translateY: 0),
              changedMesh: _rectMesh(8, 8, 88, 40),
              changedStyles: [_styleRun(DrawingPresets.yellow, highlighter: true, right: 88, bottom: 40)],
              bounds: Float32List.fromList([8, 8, 88, 40]),
            ),
            rust_scene.VisibleTile(
              id: BigInt.from(2002),
              transform: const rust_scene.Transform(scale: 1, translateX: 0, translateY: 0),
              changedMesh: _rectMesh(8, 50, 88, 80),
              changedStyles: [_styleRun(DrawingPresets.whiteInk, highlighter: false, top: 50, right: 88, bottom: 80)],
              bounds: Float32List.fromList([8, 50, 88, 80]),
            ),
          ],
          activeMesh: Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0)),
          hasOverflow: false,
        ),
      ],
      activePageIndex: 0,
      pageCount: 1,
    );
    darkPictures.update(darkFrame);
    final darkData = await _rasterize(96, 96, (canvas) => darkPictures.paint(canvas, darkFrame));
    final hlRgb = _rgbAt(darkData, 96, 48, 24);
    expect((hlRgb >> 16) & 0xFF, greaterThan(0x60), reason: 'highlight glows visibly on dark paper');
    expect(_rgbAt(darkData, 96, 48, 64), DrawingPresets.whiteInk & 0xFFFFFF, reason: 'White pen legible');

    final infData = await _rasterize(
      128,
      128,
      (canvas) => paintInfinitePaper(
        canvas,
        const ui.Size(128, 128),
        const core.PaperSpecOut(
          pattern: core.PaperPattern.grid,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.grid,
          spacingMm: 8.0,
          marginEnabled: false,
          marginMm: 25.0,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        const rust_scene.InfinitePatternFrame(
          coarseSpacingPx: 80,
          fineSpacingPx: 20,
          fineAlpha: 0.6,
          phaseXPx: 16,
          phaseYPx: 16,
        ),
      ),
    );
    expect(_rgbAt(infData, 128, 16, 40), isNot(0xFFFFFF), reason: 'coarse vertical rule painted');
    expect(_rgbAt(infData, 128, 25, 25), 0xFFFFFF, reason: 'background cell remains white');
  });

  test('PreviewCache v3 caches cover and colored page metadata across hits', () async {
    core.newConfiguredCanvas(
      config: const core.NewCanvasConfig(
        spaceKind: core.SpaceKind.pages,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: false,
        defaultPaper: core.PaperSpecOut(
          pattern: core.PaperPattern.grid,
          paperColor: 0xFFFDF6E3,
          basePattern: core.PaperPattern.grid,
          spacingMm: 8.0,
          marginEnabled: false,
          marginMm: 25.0,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        cover: core.CoverSpecOut(hasCover: true, builtInDesign: 2, showTitle: true),
        assets: [],
      ),
    );
    core.addPage(afterActive: false);
    final path = '${folders.canvases.path}/Notebook.cnvl';
    File(path).writeAsBytesSync(await core.saveDocument(canvasId: LocalStore.newCanvasId()), flush: true);

    final cache = PreviewCache(cacheDirectory: folders.cache.path);
    final first = await cache.getPreview(path);
    expect(first.status, PreviewStatus.ready);
    expect(first.spaceKind, core.SpaceKind.pages);
    expect(first.pageCount, 2);
    expect(first.hasCover, isTrue);
    expect(first.pngBytes, isNotNull);

    final second = await cache.getPreview(path);
    expect(second.status, PreviewStatus.ready);
    expect(second.spaceKind, core.SpaceKind.pages);
    expect(second.pageCount, 2);
    expect(second.hasCover, isTrue);
    expect(second.pngBytes, first.pngBytes);
  });

  testWidgets('Quick create, Setup screen, PNG import validation, and restart defaults persistence',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final pngBytes = (await tester.runAsync(coverPng))!;
    final validPng = File('${folders.root.path}/cover.png')..writeAsBytesSync(pngBytes, flush: true);
    final invalidImg = File('${folders.root.path}/not_image.png')..writeAsStringSync('not a png', flush: true);
    var nextPickedPath = invalidImg.path;

    final store = SettingsStore(directory: folders.settings.path);
    final settings = DeviceSettings(canvasFolder: folders.canvases.path, penPopupShown: true, seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});
    await tester.runAsync(() => store.save(settings));

    Future<void> pumpApp(DeviceSettings loaded) async {
      await tester.pumpWidget(CanvelisApp(
        key: UniqueKey(),
        initialSettings: loaded,
        settingsStore: store,
        previewCache: PreviewCache(cacheDirectory: folders.cache.path),
        trashStore: TrashStore(),
        journalDirectory: folders.journal.path,
        inkLayer: false,
        pickImageFile: () async => nextPickedPath,
      ));
      await pumpUntilFound(tester, find.byType(CanvasesScreen));
    }

    await pumpApp(settings);

    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('page-indicator-pill')), findsOneWidget);
    expect(find.text('1 / 1'), findsOneWidget);
    expect(core.canvasSpaceInfo().spaceKind, core.SpaceKind.pages);
    expect(core.canvasSpaceInfo().infiniteZoom, isFalse);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    await pumpUntilFound(tester, find.byKey(const ValueKey('tile-page-badge')));
    expect(find.byKey(const ValueKey('tile-page-badge')), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('setup-title-field')));

    expect(find.byKey(const ValueKey('setup-infinite-zoom-switch')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('setup-space-infinite')));
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('setup-infinite-zoom-switch')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('setup-space-pages')));
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('setup-infinite-zoom-switch')), findsNothing);

    await tester.enterText(find.byKey(const ValueKey('setup-title-field')), 'Studio Notes');
    await tester.tap(find.byKey(const ValueKey('setup-size-dropdown')));
    await _pumpFrames(tester);
    await tester.tap(find.text('Custom').last);
    await _pumpFrames(tester);

    for (final bad in ['0', '25', '2500', 'abc']) {
      await tester.enterText(find.byKey(const ValueKey('setup-custom-width')), bad);
      await _pumpFrames(tester, 2);
      expect(find.byKey(const ValueKey('setup-custom-error')), findsOneWidget, reason: 'rejects $bad');
    }

    expect(find.byKey(const ValueKey('setup-size-chip-a3')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('setup-size-dropdown')));
    await _pumpFrames(tester);
    expect(find.text('297 × 420 mm'), findsOneWidget);
    await tester.tap(find.text('A3'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('setup-orient-landscape')));
    await tester.pump();

    await tester.ensureVisible(find.byTooltip('Paper color'));
    await tester.tap(find.byTooltip('Paper color'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Paper color Dark charcoal'));
    await tester.pump();
    await tester.tap(find.text('Grid'));
    await _pumpFrames(tester);

    await tester.tap(find.byKey(const ValueKey('setup-tab-cover')));
    await _pumpFrames(tester);
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await pumpUntilFound(tester, find.text('Choose a PNG or JPEG image.'));

    nextPickedPath = validPng.path;
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await pumpUntilFound(tester, find.byTooltip('Imported cover'));
    expect(find.text('Choose a PNG or JPEG image.'), findsNothing);

    await tester.tap(find.byTooltip('Sky Blueprint'));
    await _pumpFrames(tester);

    await tester.tap(find.byKey(const ValueKey('setup-create-button')));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await _pumpFrames(tester);

    final info = core.canvasSpaceInfo();
    expect(info.pageWidthMm, closeTo(420.0, 0.5));
    expect(info.pageHeightMm, closeTo(297.0, 0.5));
    expect(info.cover.hasCover, isTrue);
    expect(info.cover.builtInDesign, 4);
    expect(info.defaultPaper.paperColor, 0xFF23262E);
    expect(info.defaultPaper.pattern, core.PaperPattern.grid);

    await _closeCanvas(tester);
    final reloaded = (await tester.runAsync(() => SettingsStore(directory: folders.settings.path).load()))!;
    await pumpApp(reloaded);
    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await _pumpFrames(tester);
    final quickInfo = core.canvasSpaceInfo();
    expect(quickInfo.pageWidthMm, closeTo(420.0, 0.5));
    expect(quickInfo.defaultPaper.paperColor, 0xFF23262E);
    expect(quickInfo.cover.builtInDesign, 4);

    await _closeCanvas(tester);
  }));

  testWidgets('Canvas options guard, Pages CRUD + Undo, Fit actions, bookmarks, and pull-below-last-page gesture',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final store = SettingsStore(directory: folders.settings.path);
    final settings = DeviceSettings(canvasFolder: folders.canvases.path, penPopupShown: true, seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});
    await tester.runAsync(() => store.save(settings));

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: folders.cache.path),
      trashStore: TrashStore(),
      journalDirectory: folders.journal.path,
      inkLayer: false,
    ));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await _pumpFrames(tester);

    final deskTap = await tester.startGesture(const Offset(120, 300), kind: PointerDeviceKind.mouse);
    await deskTap.moveTo(const Offset(180, 340));
    await deskTap.up();
    await _pumpFrames(tester);
    expect(core.canUndo(), isFalse);

    await tester.tap(find.byTooltip('More'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('inspector-section-paper')));
    await tester.tap(find.byKey(const ValueKey('inspector-section-paper')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('locked-structure-card')));
    expect(find.text('Canvas space'), findsOneWidget);
    expect(find.textContaining('A4 Portrait'), findsOneWidget);

    expect(find.text('Zoom range'), findsOneWidget);
    expect(find.text('1/10× to 16×'), findsOneWidget);
    expect(find.byKey(const ValueKey('infinite-zoom-switch')), findsNothing);
    expect(core.canvasSpaceInfo().infiniteZoom, isFalse);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('locked-structure-card')));

    core.jumpToPage(index: 0, fitMode: 1);
    await _pumpFrames(tester);
    expect(core.saveBookmark(name: 'Chapter 1'), isNull);

    await tester.tap(find.byTooltip('Hand'));
    await _pumpFrames(tester);
    List<double> firstPageRect() => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter).whereType<CanvasPainter>().single.frame.pages.first.rectScreen;
    final horizBefore = firstPageRect();
    final handHoriz = await tester.startGesture(
      const Offset(590, 410),
      kind: PointerDeviceKind.mouse,
    );
    await handHoriz.moveBy(const Offset(240, 0));
    await _pumpFrames(tester, 2);
    await handHoriz.moveBy(const Offset(-480, 0));
    await _pumpFrames(tester, 2);
    await handHoriz.up();
    await _pumpFrames(tester);
    final horizAfter = firstPageRect();
    expect((horizAfter[0] + horizAfter[2]) / 2, closeTo((horizBefore[0] + horizBefore[2]) / 2, 1.0));

    for (var i = 0; i < 6; i++) {
      await tester.sendEventToBinding(const PointerScrollEvent(
        position: Offset(960, 200),
        scrollDelta: Offset(0, -300),
      ));
      await _pumpFrames(tester);
    }
    for (var i = 0; i < 12; i++) {
      await tester.sendEventToBinding(const PointerScrollEvent(
        position: Offset(180, 700),
        scrollDelta: Offset(0, 300),
      ));
      await _pumpFrames(tester);
    }
    final zoomedOut = firstPageRect();
    expect((zoomedOut[0] + zoomedOut[2]) / 2, closeTo(590.0, 1.0));
    expect(core.zoomStep(factor: 0.7), isFalse);

    Future<void> panEdge(Offset delta, {int steps = 6}) async {
      final drag = await tester.startGesture(const Offset(590, 410), kind: PointerDeviceKind.mouse);
      for (var i = 0; i < steps; i++) {
        await drag.moveBy(delta);
        await _pumpFrames(tester);
      }
      await drag.up();
      await _pumpFrames(tester);
    }

    core.jumpToPage(index: 0, fitMode: 1);
    await _pumpFrames(tester);
    core.zoomStep(factor: 3.0);
    await _pumpFrames(tester);
    await panEdge(const Offset(400, 400));
    final tlMid = firstPageRect();
    await panEdge(const Offset(-400, -400));
    final brMid = firstPageRect();
    final midLeftMargin = tlMid[0];
    final midTopMargin = tlMid[1];
    final midRightMargin = 1180.0 - brMid[2];
    final midBottomMargin = 820.0 - brMid[3];
    expect(midLeftMargin, inInclusiveRange(10.0, 1180.0 * 0.20 + 1.0));
    expect(midRightMargin, inInclusiveRange(10.0, 1180.0 * 0.20 + 1.0));
    expect(midTopMargin, inInclusiveRange(10.0, 820.0 * 0.20 + 1.0));
    expect(midBottomMargin, inInclusiveRange(10.0, 820.0 * 0.20 + 1.0));

    core.zoomStep(factor: 10.0);
    await _pumpFrames(tester);
    await panEdge(const Offset(1200, 1200), steps: 18);
    final tlMax = firstPageRect();
    await panEdge(const Offset(-1200, -1200), steps: 18);
    final brMax = firstPageRect();
    expect(tlMax[0], inInclusiveRange(5.0, midLeftMargin - 10.0));
    expect(1180.0 - brMax[2], inInclusiveRange(5.0, midRightMargin - 10.0));
    expect(tlMax[1], inInclusiveRange(5.0, midTopMargin - 10.0));
    expect(820.0 - brMax[3], inInclusiveRange(5.0, midBottomMargin - 10.0));

    core.jumpToPage(index: 0, fitMode: 1);
    await _pumpFrames(tester);

    double? lastPageBottom() => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter).whereType<CanvasPainter>().single.frame.lastPageBottomY;
    final beforeHand = lastPageBottom()!;
    final handPull = await tester.startGesture(
      const Offset(590, 700),
      kind: PointerDeviceKind.mouse,
    );
    await handPull.moveBy(const Offset(0, -180));
    await _pumpFrames(tester, 2);
    expect(lastPageBottom(), lessThan(beforeHand));
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsNothing);
    await handPull.up();
    await _pumpFrames(tester);
    expect(core.listPages().length, 1);
    expect(core.canUndo(), isFalse);
    core.jumpToPage(index: 0, fitMode: 1);
    await _pumpFrames(tester);

    final partialPull = await tester.startGesture(
      const Offset(590, 500),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await partialPull.moveBy(const Offset(0, -50));
    await _pumpFrames(tester, 2);
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsOneWidget);
    expect(find.text('Release to add page'), findsNothing);
    await partialPull.up();
    await _pumpFrames(tester);
    expect(core.listPages().length, 1);

    await tester.sendEventToBinding(const PointerScrollEvent(
      position: Offset(590, 500),
      scrollDelta: Offset(0, 800),
    ));
    await _pumpFrames(tester);
    expect(core.listPages().length, 1);

    core.jumpToPage(index: 0, fitMode: 1);
    await _pumpFrames(tester);
    final beforeTouchpad = firstPageRect();
    final touchpad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await touchpad.panZoomStart(const Offset(590, 500));
    await touchpad.panZoomUpdate(const Offset(590, 500), pan: const Offset(0, -30));
    await touchpad.panZoomUpdate(const Offset(590, 500), pan: const Offset(0, -50));
    await _pumpFrames(tester, 2);
    expect(firstPageRect()[1], closeTo(beforeTouchpad[1] - 50, 1));
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsOneWidget);
    await touchpad.panZoomEnd();
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsNothing);
    expect(core.listPages().length, 1);

    final beforePinch = firstPageRect();
    double pageHeight(List<double> rect) => rect[3] - rect[1];
    await touchpad.panZoomStart(const Offset(590, 500));
    await touchpad.panZoomUpdate(const Offset(590, 500), scale: 1.5);
    await touchpad.panZoomUpdate(const Offset(590, 500), scale: 2);
    await touchpad.panZoomEnd();
    await _pumpFrames(tester);
    final spread = firstPageRect();
    expect(pageHeight(spread), closeTo(pageHeight(beforePinch) * 2, 1));
    expect(500 - spread[1], closeTo((500 - beforePinch[1]) * 2, 1));
    await touchpad.panZoomStart(const Offset(590, 500));
    await touchpad.panZoomUpdate(const Offset(590, 500), scale: 0.5);
    await touchpad.panZoomEnd();
    await _pumpFrames(tester);
    expect(pageHeight(firstPageRect()), closeTo(pageHeight(beforePinch), 1));

    await tester.tap(find.byTooltip('Highlighter'));
    await _pumpFrames(tester);
    CanvasDock dock() => tester.widget<CanvasDock>(find.byType(CanvasDock));
    expect(dock().selectedTool, core.Tool.highlight);
    expect(dock().handSelected, isFalse);

    final fullPull = await tester.startGesture(
      const Offset(590, 700),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    final startBottom = lastPageBottom()!;
    await fullPull.moveBy(const Offset(0, -159));
    await _pumpFrames(tester, 2);
    expect(lastPageBottom(), closeTo(startBottom - 159, 1));
    expect(find.text('Pull further to add page'), findsOneWidget);
    await fullPull.moveBy(const Offset(0, -10));
    await _pumpFrames(tester, 2);
    expect(find.text('Release to add page'), findsOneWidget);
    await fullPull.up();
    await _pumpFrames(tester);
    expect(core.listPages().length, 2);
    expect(dock().handSelected, isFalse);
    expect(dock().selectedTool, core.Tool.highlight);
    expect(find.text('2 / 2'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await _pumpFrames(tester);
    expect(find.text('1 / 2'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
    final movedPageId = core.listPages()[0].pageId;

    await tester.tap(find.byKey(const ValueKey('page-menu-0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Move down'));
    await _pumpFrames(tester);
    expect(core.listPages()[1].pageId, movedPageId);
    expect(core.jumpToBookmark(index: 0), isTrue);
    expect(core.canvasSpaceInfo().activePageIndex, 1);

    await tester.tap(find.byKey(const ValueKey('page-menu-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Duplicate'));
    await _pumpFrames(tester);
    expect(core.listPages().length, 3);

    await tester.tap(find.byKey(const ValueKey('page-menu-2')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Delete'));
    await _pumpFrames(tester);
    expect(core.listPages().length, 2);

    await tester.tap(find.byKey(const ValueKey('pages-fit-width-button')));
    await _pumpFrames(tester);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

    await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('pages-add-end-button')));
    await tester.tap(find.byKey(const ValueKey('page-menu-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Delete'));
    await _pumpFrames(tester);
    expect(core.listPages().length, 1);
    expect(find.text('A Pages canvas keeps at least 1 page.'), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await pumpUntilGone(tester, find.byKey(const ValueKey('pages-add-end-button')));

    await tester.tap(find.byTooltip('Undo'));
    await _pumpFrames(tester);
    expect(core.listPages().length, 2);

    core.newConfiguredCanvas(
      config: const core.NewCanvasConfig(
        spaceKind: core.SpaceKind.infinite,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: true,
        defaultPaper: core.PaperSpecOut(
          pattern: core.PaperPattern.dotted,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.dotted,
          spacingMm: 8.0,
          marginEnabled: false,
          marginMm: 25.0,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        cover: PaperPalette.noCover,
        assets: [],
      ),
    );
    await _pumpFrames(tester);
    expect(find.byKey(const ValueKey('page-indicator-pill')), findsNothing);
    final infPull = await tester.startGesture(
      const Offset(590, 700),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await infPull.moveBy(const Offset(0, -180));
    await _pumpFrames(tester, 2);
    expect(find.byKey(const ValueKey('pull-to-add-indicator')), findsNothing);
    await infPull.up();
    await _pumpFrames(tester);

    await _closeCanvas(tester);
  }));

  test('all 24 page templates have distinct labels and reopen with the same pattern', () async {
    final patterns = core.PaperPattern.values.where((p) =>
        p != core.PaperPattern.customPattern && p != core.PaperPattern.customImage);
    expect(patterns.map(paperPatternLabel).toSet(), hasLength(24));
    for (final pattern in patterns) {
      core.newConfiguredCanvas(config: CanvasSetupDefaults(paperPattern: pattern).toNewCanvasConfig());
      final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
      core.newCanvas();
      await core.openDocument(bytes: bytes);
      expect(core.listPages().single.paper.pattern, pattern);
    }
  });

  testWidgets('more templates selects a page design and stays out of infinite paper', (tester) async {
    for (final pages in [true, false]) {
      var spec = PaperPalette.defaultPaperSpec;
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(
        body: SingleChildScrollView(child: SizedBox(width: 308, child: StatefulBuilder(
          builder: (context, update) => PaperPickerControls(
            spec: spec, allowImageBackground: pages, allowMargin: pages,
            onChanged: (value) => update(() => spec = value),
          ),
        ))),
      )));
      final expand = find.text('More templates');
      if (!pages) {
        expect(expand, findsNothing);
        continue;
      }
      await tester.tap(expand);
      await tester.pumpAndSettle();
      Size? first;
      for (final pattern in pageTemplates) {
        final tile = find.byKey(ValueKey('paper-card-${pattern.name}'));
        first ??= tester.getSize(tile);
        expect(tester.getSize(tile), first);
        await tester.ensureVisible(tile);
        await tester.pumpAndSettle();
        await tester.tap(tile);
        await tester.pumpAndSettle();
        expect(spec.pattern, pattern);
      }
    }
  });

  testWidgets('custom paper color can be reused as a pattern without changing opacity', (tester) async {
    final colors = <int>[];
    var spec = copyPaper(PaperPalette.defaultPaperSpec, pattern: core.PaperPattern.customPattern,
        basePattern: core.PaperPattern.dotted, lineColor: 0x40667788);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(
      body: SingleChildScrollView(child: SizedBox(width: 308, child: StatefulBuilder(
        builder: (context, update) => PaperPickerControls(
          spec: spec, allowImageBackground: false, allowMargin: false, colors: colors,
          onAddColor: colors.add, onChanged: (value) => update(() => spec = value),
        ),
      ))),
    )));
    await tester.tap(find.byTooltip('Paper color'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Add custom color'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('color-picker-hex')), '112233');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Swatches'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '255');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add color'));
    await tester.pumpAndSettle();
    expect(colors, [0xff1122ff]);
    expect(spec.paperColor, colors.single);
    await tester.tap(find.byTooltip('Pattern color'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Line color 1122FF'));
    await tester.pumpAndSettle();
    expect(spec.lineColor, 0x401122ff);
    expect(colors, hasLength(1));
  });

  testWidgets('paper spacing and opacity edit the selected pattern directly', (tester) async {
    for (final pages in [true, false]) {
      var spec = PaperPalette.defaultPaperSpec;
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(
        body: SingleChildScrollView(child: SizedBox(width: 308, child: StatefulBuilder(
          builder: (context, update) => PaperPickerControls(
            spec: spec, allowImageBackground: pages, allowMargin: pages,
            onChanged: (value) => update(() => spec = value),
          ),
        ))),
      )));
      for (final pattern in [core.PaperPattern.grid, core.PaperPattern.lined, core.PaperPattern.dotted]) {
        await tester.tap(find.byKey(ValueKey('paper-card-${pattern.name}')));
        await tester.pump();
        expect(find.text('Spacing'), findsOneWidget);
        final slider = find.byKey(const ValueKey('paper-spacing'));
        tester.widget<Slider>(slider).onChanged!(12.5);
        await tester.pump();
        expect(spec.basePattern, pattern);
        expect(spec.pattern, core.PaperPattern.customPattern);
        expect(spec.spacingMm, 12.5);
        tester.widget<Slider>(find.byKey(const ValueKey('paper-opacity'))).onChanged!(25);
        await tester.pump();
        expect(spec.lineColor >> 24, 64);
        await tester.ensureVisible(find.byTooltip('Pattern color'));
        await tester.tap(find.byTooltip('Pattern color'));
        await tester.pumpAndSettle();
        await tester.tap(find.bySemanticsLabel('Line color Teal'));
        await tester.pump();
        expect(spec.lineColor, 0x4014B8A6);
        await tester.tap(find.text('Reset'));
        await tester.pump();
        expect(spec.pattern, pattern);
        expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'Reset')).onPressed, isNull);
        expect(tester.widget<Slider>(slider).value, pages && pattern != core.PaperPattern.lined ? 5 : 8);
      }
    }
  });

  testWidgets('4-size layout verification across library, setup, paged canvas, options, and pages panel',
      (tester) => _onLinux(() async {
    final semantics = tester.ensureSemantics();
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    try {

    const sizes = [
      Size(375, 740),
      Size(820, 1180),
      Size(1180, 820),
      Size(1440, 900),
    ];

    final store = SettingsStore(directory: folders.settings.path);
    final settings = DeviceSettings(
      canvasFolder: folders.canvases.path,
      penPopupShown: true,
      seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
    );
    await tester.runAsync(() => store.save(settings));

    for (final size in sizes) {
      tester.view.physicalSize = size;

      await tester.pumpWidget(CanvelisApp(
        key: UniqueKey(),
        initialSettings: settings,
        settingsStore: store,
        previewCache: PreviewCache(cacheDirectory: folders.cache.path),
        trashStore: TrashStore(),
        journalDirectory: folders.journal.path,
        inkLayer: false,
      ));
      await pumpUntilFound(tester, find.byType(CanvasesScreen));
      expect(tester.takeException(), isNull, reason: 'Library at $size');

      final createRect = tester.getRect(
        find.ancestor(of: find.text('New canvas'), matching: find.byType(InkWell)).first,
      );
      final setupRect = tester.getRect(find.byKey(const ValueKey('new-canvas-setup-button')));
      expect(createRect.height >= 48 && setupRect.width >= 48 && setupRect.height >= 48, isTrue,
        reason: 'FAB targets at $size');
      expect(setupRect.right <= size.width && createRect.left >= 0, isTrue, reason: 'FAB inside $size');

      await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
      await pumpUntilFound(tester, find.byKey(const ValueKey('setup-create-button')));
      expect(tester.takeException(), isNull, reason: 'Setup at $size');
      expect(tester.getSize(find.byKey(const ValueKey('setup-space-infinite'))),
          tester.getSize(find.byKey(const ValueKey('setup-space-pages'))));
      final createBtnRect = tester.getRect(find.byKey(const ValueKey('setup-create-button')));
      expect(createBtnRect.width >= 48 && createBtnRect.height >= 48, isTrue);

      await tester.tap(find.byKey(const ValueKey('setup-create-button')));
      await pumpUntilFound(tester, find.byType(CanvasScreen));
      await _pumpFrames(tester);

      for (final dockPos in [
        ToolPosition.bottom,
        ToolPosition.right,
      ]) {
        await tester.pumpWidget(CanvelisApp(
          key: UniqueKey(),
          initialSettings: settings.copyWith(defaultToolPosition: dockPos),
          settingsStore: store,
          previewCache: PreviewCache(cacheDirectory: folders.cache.path),
          trashStore: TrashStore(),
          journalDirectory: folders.journal.path,
          inkLayer: false,
        ));
        await pumpUntilFound(tester, find.byType(CanvasesScreen));
        await tester.tap(find.text('New canvas'));
        await pumpUntilFound(tester, find.byType(CanvasScreen));
        await _pumpFrames(tester);
        expect(tester.takeException(), isNull, reason: 'Canvas $dockPos at $size');

        final pillFinder = find.byKey(const ValueKey('page-indicator-pill'));
        expect(pillFinder, findsOneWidget);
        final pillRect = tester.getRect(pillFinder);
        expect(pillRect.width >= 48 && pillRect.height >= 48, isTrue, reason: 'Pill size at $size');
        expect(
          find.bySemanticsLabel(RegExp(r'^Page \d+ of \d+, open pages$')),
          findsOneWidget,
          reason: 'semantics label=${tester.getSemantics(pillFinder)}',
        );

        final topBarRect = tester.getRect(
          find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(Material)).first,
        );
        final dockRect = tester.getRect(find.byType(CanvasDock));
        final mmRect = tester.getRect(find.byKey(const ValueKey('minimap-card')));
        expect(pillRect.overlaps(topBarRect), isFalse, reason: 'Pill vs TopBar $size $dockPos');
        expect(pillRect.overlaps(dockRect), isFalse, reason: 'Pill vs Dock $size $dockPos');
        expect(pillRect.overlaps(mmRect), isFalse, reason: 'Pill vs Minimap $size $dockPos');
      }

      await tester.tap(find.byKey(const ValueKey('page-indicator-pill')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byKey(const ValueKey('pages-add-end-button')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'Pages panel at $size');
      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byKey(const ValueKey('pages-add-end-button')), findsNothing);

      await tester.tap(find.byTooltip('More'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byKey(const ValueKey('inspector-section-paper')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byKey(const ValueKey('locked-structure-card')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'Canvas options at $size');
      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byKey(const ValueKey('locked-structure-card')), findsNothing);
    }

    await _closeCanvas(tester);
    } finally {
      semantics.dispose();
    }
  }));

  testWidgets('Pull-to-add-page indicator tracks the last page across phone, tablet, and desktop',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const sizes = [
      Size(375, 740),
      Size(820, 1180),
      Size(1440, 900),
    ];
    final store = SettingsStore(directory: folders.settings.path);
    final settings = DeviceSettings(
      canvasFolder: folders.canvases.path,
      penPopupShown: true,
      seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
    );
    await tester.runAsync(() => store.save(settings));

    for (final size in sizes) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(CanvelisApp(
        key: UniqueKey(),
        initialSettings: settings,
        settingsStore: store,
        previewCache: PreviewCache(cacheDirectory: folders.cache.path),
        trashStore: TrashStore(),
        journalDirectory: folders.journal.path,
        inkLayer: false,
      ));
      await pumpUntilFound(tester, find.byType(CanvasesScreen));
      await tester.tap(find.text('New canvas'));
      await pumpUntilFound(tester, find.byType(CanvasScreen));
      core.jumpToPage(index: 0, fitMode: 1);
      await _pumpFrames(tester);

      core.FrameOut currentFrame() => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((paint) => paint.painter)
          .whereType<CanvasPainter>()
          .single
          .frame;

      final zoom = await tester.createGesture(kind: PointerDeviceKind.trackpad);
      final center = size.center(Offset.zero);
      await zoom.panZoomStart(center);
      await zoom.panZoomUpdate(center, scale: .25);
      await zoom.panZoomEnd();
      await _pumpFrames(tester);
      final indicator = find.byKey(const ValueKey('pull-to-add-indicator'));
      final drag = await tester.startGesture(
        Offset(size.width * 0.5, size.height * 0.65),
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );

      final startBottom = currentFrame().lastPageBottomY!;
      expect(startBottom, lessThan(size.height * .75));
      expect(indicator, findsNothing);
      await drag.moveBy(Offset(0, -size.height * .1));
      await _pumpFrames(tester, 2);
      expect(indicator, findsOneWidget, reason: 'Visible after first pull at $size');
      final f1 = currentFrame();
      final bottom1 = f1.lastPageBottomY!;
      expect(bottom1, closeTo(startBottom - size.height * .1, 1));
      expect(find.text('Pull further to add page'), findsOneWidget);
      final rect1 = f1.pages.last.rectScreen;
      final pageCenter1 = (rect1[0] + rect1[2]) / 2.0;
      final top1 = tester.getTopLeft(indicator).dy;
      final center1 = tester.getCenter(indicator).dx;
      expect(top1, closeTo(bottom1 + 14.0, 2.0), reason: 'Below page at step 1 ($size)');
      expect(center1, closeTo(pageCenter1, 2.0), reason: 'Horizontally centered at step 1 ($size)');

      final dx2 = size.width >= 600 ? 70.0 : 30.0;
      await drag.moveBy(Offset(dx2, 1 - size.height * .1));
      await _pumpFrames(tester, 2);
      expect(find.text('Pull further to add page'), findsOneWidget);
      await drag.moveBy(const Offset(0, -1));
      await _pumpFrames(tester, 2);
      expect(indicator, findsOneWidget, reason: 'Visible after second pull at $size');
      final f2 = currentFrame();
      final bottom2 = f2.lastPageBottomY!;
      expect(bottom2, closeTo(startBottom - size.height * .2, 1));
      expect(find.text('Release to add page'), findsOneWidget);
      final rect2 = f2.pages.last.rectScreen;
      final pageCenter2 = (rect2[0] + rect2[2]) / 2.0;
      final top2 = tester.getTopLeft(indicator).dy;
      final center2 = tester.getCenter(indicator).dx;
      expect(top2, closeTo(bottom2 + 14.0, 2.0), reason: 'Below page at step 2 ($size)');
      expect(top2 - top1, closeTo(bottom2 - bottom1, 2.0), reason: 'Moves vertically with page ($size)');
      expect(center2, closeTo(pageCenter2, 2.0), reason: 'Moves horizontally with page ($size)');

      await drag.moveBy(Offset(0, -size.height));
      await _pumpFrames(tester, 2);
      expect(indicator, findsOneWidget, reason: 'Visible after pulling past the threshold ($size)');
      expect(
        tester.getTopLeft(indicator).dy,
        greaterThanOrEqualTo(8.0 + CanvasTopBar.actionSize),
        reason: 'Clamped below top bar at $size',
      );
      expect(tester.takeException(), isNull, reason: 'No overflow when clamped at $size');

      await drag.cancel();
      await _pumpFrames(tester);
    }

    await _closeCanvas(tester);
  }));
}
