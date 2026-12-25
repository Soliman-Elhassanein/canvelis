import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/screens/canvas_options_sheet.dart';
import 'package:canvelis/screens/new_canvas_screen.dart';
import 'package:canvelis/screens/paper_cover_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _CoverEngine extends RustEngine {
  _CoverEngine({required core.CoverSpecOut initialCover, this.nextError})
    : info = core.CanvasSpaceInfo(
        spaceKind: core.SpaceKind.pages,
        infiniteZoom: false,
        pageWidthMm: 210,
        pageHeightMm: 297,
        pageCount: 1,
        activePageIndex: 0,
        defaultPaper: PaperPalette.defaultPaperSpec,
        cover: initialCover,
      );

  core.CanvasSpaceInfo info;
  String? nextError;
  int _nextAssetId = 10;

  @override
  core.CanvasSpaceInfo canvasSpaceInfo() => info;

  @override
  List<core.PageSummaryOut> listPages() => [
    core.PageSummaryOut(
      pageId: BigInt.one,
      pageNumber: 1,
      widthMm: info.pageWidthMm,
      heightMm: info.pageHeightMm,
      paper: info.defaultPaper,
    ),
  ];

  @override
  int registerImageAsset(List<int> bytes, {required int widthPx, required int heightPx, required bool mimeIsJpeg}) =>
      _nextAssetId++;

  @override
  String? setCover(core.CoverSpecOut cover) {
    final err = nextError;
    if (err != null) return err;
    info = core.CanvasSpaceInfo(
      spaceKind: info.spaceKind,
      infiniteZoom: info.infiniteZoom,
      pageWidthMm: info.pageWidthMm,
      pageHeightMm: info.pageHeightMm,
      pageCount: info.pageCount,
      activePageIndex: info.activePageIndex,
      defaultPaper: info.defaultPaper,
      cover: cover,
    );
    return null;
  }
}

Future<(ui.Image, Uint8List)> _solidPng(Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 32, 32));
  canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 32, 32), ui.Paint()..color = color);
  final picture = recorder.endRecording();
  final image = await picture.toImage(32, 32);
  final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  picture.dispose();
  return (image, data.buffer.asUint8List());
}

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 150 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(finder, findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late File blueFile;
  late File redFile;
  late ui.Image blueImage;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('canvelis-cover-import-');
    final (image, blueBytes) = await _solidPng(const Color(0xFF1E64E8));
    blueImage = image;
    final (redImage, redBytes) = await _solidPng(const Color(0xFFD93025));
    redImage.dispose();
    blueFile = File('${temp.path}/blue.png')..writeAsBytesSync(blueBytes, flush: true);
    redFile = File('${temp.path}/red.png')..writeAsBytesSync(redBytes, flush: true);
  });

  tearDown(() {
    if (!blueImage.debugDisposed) blueImage.dispose();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  testWidgets('refused cover keeps existing assetImages preview and shows error', (tester) async {
    var mutated = 0;
    final engine = _CoverEngine(
      initialCover: const core.CoverSpecOut(hasCover: true, showTitle: true, imageAssetId: 1),
      nextError: 'Finish the active stroke first',
    );
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: canvasOptionsSection(
            engine: engine,
            canvasTitle: 'Notebook',
            assetImages: {1: blueImage},
            onMutated: () => mutated++,
            revision: 0,
            cover: true,
            pickImagePath: () async => redFile.path,
          ),
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await _pumpUntilFound(tester, find.text('Finish the active stroke first'));
    final controls = tester.widget<CoverPickerControls>(find.byType(CoverPickerControls));
    expect(mutated, 0);
    expect(controls.coverImage, same(blueImage));
    expect(blueImage.debugDisposed, isFalse);
  });

  testWidgets('refused second cover keeps accepted local preview and shows error', (tester) async {
    var mutated = 0;
    var nextPath = blueFile.path;
    final engine = _CoverEngine(initialCover: PaperPalette.noCover);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: canvasOptionsSection(
            engine: engine,
            canvasTitle: 'Notebook',
            assetImages: const {},
            onMutated: () => mutated++,
            revision: 0,
            cover: true,
            pickImagePath: () async => nextPath,
          ),
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await _pumpUntilFound(tester, find.byTooltip('Imported cover'));
    final accepted = tester.widget<CoverPickerControls>(find.byType(CoverPickerControls)).coverImage;
    expect(accepted, isNotNull);
    expect(mutated, 1);

    nextPath = redFile.path;
    engine.nextError = 'Cover too large';
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await _pumpUntilFound(tester, find.text('Cover too large'));
    final after = tester.widget<CoverPickerControls>(find.byType(CoverPickerControls)).coverImage;
    expect(mutated, 1);
    expect(after, same(accepted));
    expect(accepted!.debugDisposed, isFalse);
  });

  testWidgets('new canvas counter stops slow cover and paper picks from replacing newer choices', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(tester.view.reset);

    var waiting = Completer<String?>();
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showNewCanvasScreen(
              context: context,
              settings: const DeviceSettings(),
              viewportWidth: 1180,
              pickImagePath: () => waiting.future,
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('setup-tab-cover')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('cover-import-image-button')));
    await tester.pump();
    await tester.tap(find.byTooltip('Sky Blueprint'));
    await tester.pump();
    waiting.complete(blueFile.path);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Imported cover'), findsNothing);
    expect(tester.widget<CoverPickerControls>(find.byType(CoverPickerControls)).cover.builtInDesign, 4);

    waiting = Completer<String?>();
    await tester.tap(find.byKey(const ValueKey('setup-tab-pages')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('paper-card-customImage')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('paper-card-grid')));
    await tester.pump();
    waiting.complete(blueFile.path);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('paper-import-image-button')), findsNothing);
    expect(tester.widget<PaperPickerControls>(find.byType(PaperPickerControls)).spec.pattern, core.PaperPattern.grid);
  });
}
