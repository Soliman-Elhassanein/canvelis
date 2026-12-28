import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_screen_upload.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/embeds/web_window.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_toast.dart';
import 'package:canvelis/screens/copy_area.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pills.dart';
import '../support/pump.dart';
import '../support/render_frames.dart' as frames;

const _size = Size(1180, 820);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late String canvasPath;
  late Uint8List original;
  late List<String> picks;
  late List<String?> initialDirs;
  late String Function(String suggested) place;
  DeviceSettings? saved;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-export-canvas-');
    addTearDown(() => root.delete(recursive: true));
    picks = [];
    initialDirs = [];
    saved = null;
  });

  Future<void> finish(WidgetTester tester, String says) async {
    await pumpUntilFound(tester, find.text(says));
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> open(WidgetTester tester, {int pages = 0, DeviceSettings? initialSettings}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = _size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    if (pages > 0) {
      core.newConfiguredCanvas(config: core.NewCanvasConfig(
        spaceKind: core.SpaceKind.pages,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: false,
        defaultPaper: PaperPalette.defaultPaperSpec,
        cover: PaperPalette.noCover,
        assets: const [],
      ));
      for (var i = 1; i < pages; i++) {
        core.addPage(afterActive: true);
      }
    }
    canvasPath = '${root.path}/Notes.cnvl';
    original = await tester.runAsync(() => core.saveDocument(canvasId: LocalStore.newCanvasId())) as Uint8List;
    File(canvasPath).writeAsBytesSync(original);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.dark(),
      home: CanvasScreen(
        inkLayer: false,
        title: 'Notes',
        canvasPath: canvasPath,
        settings: initialSettings ?? const DeviceSettings(
          penPopupShown: true,
          defaultToolPosition: ToolPosition.left,
          seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
        ),
        onUpdateSettings: (next) async => saved = next,
        pickExportLocation: (suggested, format, {initialDirectory}) async {
          picks.add(suggested);
          initialDirs.add(initialDirectory);
          return place(suggested);
        },
      ),
    ));
    await tester.pump();
    if (pages > 0) {
      core.jumpToPage(index: 0, fitMode: 1);
      await tester.pump();
    }
  }

  Future<void> path(WidgetTester tester, List<Offset> points) async {
    final gesture = await tester.startGesture(points.first, kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (final p in points.skip(1)) {
      await gesture.moveTo(p);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
  }

  Future<void> openSheet(WidgetTester tester) async {
    if (find.byKey(const ValueKey('inspector-section-view')).evaluate().isEmpty) {
      await tester.tap(find.byKey(const ValueKey('inspector-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    }
    await tester.tap(find.byKey(const ValueKey('inspector-section-view')));
    await tester.pump();
    final button = find.widgetWithText(OutlinedButton, 'Export');
    await tester.ensureVisible(button);
    await tester.pump();
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await pumpUntilExportReady(tester);
  }

  Future<void> chooseCanvelisFile(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('export-format')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Canvelis file').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await pumpUntilExportReady(tester);
  }

  Future<void> choose(WidgetTester tester, String row, String label) async {
    await tester.tap(find.byKey(ValueKey('export-$row')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(label).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await pumpUntilExportReady(tester);
  }

  Future<(int, int, ByteData)> decode(WidgetTester tester, String path) async => (await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(File(path).readAsBytesSync());
    final image = (await codec.getNextFrame()).image;
    final data = (await image.toByteData())!;
    return (image.width, image.height, data);
  }))!;

  int pixelAt((int, int, ByteData) image, int x, int y) {
    final (width, _, rgba) = image;
    return _pixelAtRgba(rgba, width, x, y);
  }

  Future<void> exportTo(WidgetTester tester, String name) async {
    place = (_) => '${root.path}/$name';
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await finish(tester, 'Exported $name');
  }

  testWidgets('area overlay cancels empty bounds and copies one normalized rectangle on release', (tester) async {
    final copied = <Rect>[];
    var cancelled = 0;
    Future<void> start() => tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Material(
      child: CopyArea(key: UniqueKey(), cancel: () => cancelled++, copy: copied.add),
    )));
    await start();
    await tester.tapAt(const Offset(120, 200));
    expect(cancelled, 1);
    expect(copied, isEmpty);
    await start();
    final drag = await tester.startGesture(const Offset(400, 350));
    await drag.moveTo(const Offset(150, 170));
    expect(copied, isEmpty);
    await drag.up();
    expect(copied, [const Rect.fromLTRB(150, 170, 400, 350)]);
  });

  testWidgets('Screenshot opens from the header and keyboard and cancels without drawing', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('Screenshot'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Drag to screenshot'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    for (final modifier in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft]) {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final gesture = await tester.startGesture(const Offset(650, 500));
      await gesture.moveTo(const Offset(250, 200));
      await tester.pump();
      expect(find.text('Drag to screenshot'), findsOneWidget);
      if (modifier == LogicalKeyboardKey.metaLeft) {
        await gesture.cancel();
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await gesture.up();
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Drag to screenshot'), findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a reverse area drag over paper and desk matches the same pixels in a screen PNG', (tester) async {
    await open(tester, pages: 2);
    await path(tester, [const Offset(500, 300), const Offset(600, 320), const Offset(700, 300)]);
    final snapshot = core.exportSnapshot(viewportW: _size.width, viewportH: _size.height);
    final area = Rect.fromPoints(const Offset(932.25, 790), const Offset(245.5, 142));
    final bytes = await tester.runAsync(() async {
      final geometry = await core.exportGeometry(snapshot: snapshot, range: geo.ExportRange.screen, unit: geo.ExportUnit.px);
      final full = await geometryPng(geometry, screenPngSize(_size), HighlighterOverlap.blend, null, true);
      File('${root.path}/full.png').writeAsBytesSync(full);
      return areaPng(snapshot, area, HighlighterOverlap.blend, (_, _, _, _, _) => const Stream.empty(), {});
    });
    File('${root.path}/crop.png').writeAsBytesSync(bytes!);
    final full = await decode(tester, '${root.path}/full.png');
    final crop = await decode(tester, '${root.path}/crop.png');
    expect((crop.$1, crop.$2), (1374, 1296));
    for (var y = 0; y < crop.$2; y += 7) {
      for (var x = 0; x < crop.$1; x += 7) {
        expect(pixelAt(crop, x, y), pixelAt(full, x + 491, y + 284), reason: '($x, $y)');
      }
    }
    await expectLater(areaPng(snapshot, const Rect.fromLTWH(0, 0, 20000, 20000),
        HighlighterOverlap.blend, (_, _, _, _, _) => const Stream.empty(), {}), throwsA(isA<AreaTooLarge>()));
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  _embedExportComparison();

  test('screen PNG keeps lifted ink above committed ink on the first drag frame', () async {
    const size = Size(1200, 700);
    final presenter = FlutterPresenter()..viewport = size;
    addTearDown(presenter.dispose);
    presenter.update(frames.infinite([
      frames.tile(5, mesh: frames.square(87, 410, 103, 500)),
      frames.tile(1, mesh: frames.square(35, 357, 225, 373)),
    ]));
    final dragged = frames.infinite(
      [frames.tile(5)],
      selection: frames.selected(
        lifted: [frames.tile(1)],
        bounds: [35, 357, 225, 373],
        pivot: [130, 365],
        dy: 85,
      ),
    );
    presenter.update(dragged);
    final codec = await ui.instantiateImageCodec(await screenPng(presenter, dragged, size));
    addTearDown(codec.dispose);
    final image = (await codec.getNextFrame()).image;
    addTearDown(image.dispose);
    expect((image.width, image.height), (2400, 1400));
    final pixels = (await image.toByteData())!;
    int rgba(int x, int y) => pixels.getUint32((2 * y * image.width + 2 * x) * 4);
    expect(rgba(95, 450), 0xc62828ff);
    expect(rgba(170, 450), 0xc62828ff);
    expect(rgba(170, 365), 0xffffffff);
    expect(rgba(95, 475), 0x0277bdff);
  });

  test('PNG, PDF and SVG exports include a cleaned image without device markers', () async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16667));
    await AddImages().run(['test/fixtures/embeds/intake/device.png']);
    await AddImages(at: (700, 400)).run(['test/fixtures/embeds/clean/transparent.png']);
    expect(core.listEmbeds(), hasLength(2));
    final export = CanvasExport(
      snapshot: core.exportSnapshot(viewportW: 1000, viewportH: 800),
      pages: false,
      overlap: HighlighterOverlap.blend,
      screenPng: null,
    );
    for (final format in [ExportFormat.png, ExportFormat.pdf, ExportFormat.svg]) {
      final bytes = await export.bytes(ExportChoice(format, ExportRange.screen));
      expect(latin1.decode(bytes), isNot(contains('CNVL')), reason: format.name);
      switch (format) {
        case ExportFormat.png:
          final codec = await ui.instantiateImageCodec(bytes);
          final image = (await codec.getNextFrame()).image;
          try {
            final rgba = (await image.toByteData())!;
            expect(pixelAt((image.width, image.height, rgba), image.width ~/ 2, image.height ~/ 2),
                isNot(anyOf(0xFFFFFF, 0xBDBDBD)));
          } finally {
            image.dispose();
            codec.dispose();
          }
        case ExportFormat.pdf:
          expect(latin1.decode(bytes), contains('/Subtype /Image'));
          expect(latin1.decode(bytes), contains('/SMask'));
        case ExportFormat.svg:
          final data = RegExp(r'data:image/png;base64,([^"]+)').firstMatch(utf8.decode(bytes));
          final png = ByteData.sublistView(base64Decode(data!.group(1)!));
          for (var i = 8; i + 12 <= png.lengthInBytes;) {
            final length = png.getUint32(i);
            final type = String.fromCharCodes(List.generate(4, (j) => png.getUint8(i + 4 + j)));
            final chunk = png.buffer.asUint8List(i + 8, length);
            expect(latin1.decode(chunk), isNot(contains('CNVL')));
            if (type == 'iCCP') {
              final profile = ZLibDecoder().convert(chunk.sublist(chunk.indexOf(0) + 2));
              expect(latin1.decode(profile), isNot(contains('CNVL')));
              expect(latin1.decode(profile), isNot(contains('\u0000C\u0000N\u0000V\u0000L')));
            }
            i += length + 12;
          }
        case ExportFormat.canvelis:
          fail('unexpected format');
      }
    }
  });

  testWidgets('the export sheet counts all floating states and hides the notice for a Canvelis copy', (tester) async {
    await open(tester);
    await tester.runAsync(() => AddImages().run(List.filled(4, 'test/fixtures/embeds/clean/opaque.png')));
    final ids = core.listEmbeds().map((embed) => embed.id).toList();
    expect(ids, hasLength(4));
    expect(core.floatEmbed(id: ids[0]), isTrue);
    expect(core.floatEmbed(id: ids[1]), isTrue);
    expect(core.floatEmbed(id: ids[2]), isTrue);
    expect(core.setFloatingEmbedState(id: ids[1], state: core.FloatingState.minimized), isTrue);
    expect(core.setFloatingEmbedState(id: ids[2], state: core.FloatingState.closed), isTrue);
    await tester.pump();
    await openSheet(tester);
    const notice = "3 floating embeds won't be in this file. Pin them to include them.";
    expect(find.text(notice), findsOneWidget);
    await chooseCanvelisFile(tester);
    expect(find.text(notice), findsNothing);
    await exportTo(tester, 'Embeds.cnvl');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => core.openDocument(bytes: File('${root.path}/Embeds.cnvl').readAsBytesSync()));
    expect(core.listEmbeds().map((embed) => embed.state), unorderedEquals([
      null, core.FloatingState.open, core.FloatingState.minimized, core.FloatingState.closed,
    ]));
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('screen PNG keeps ink that leaves the viewport while the export sheet is open', (tester) async {
    await open(tester);
    await path(tester, const [Offset(1030, 410), Offset(1070, 410), Offset(1110, 410)]);
    await openSheet(tester);
    CanvasPainter canvas() => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter).whereType<CanvasPainter>().single;
    expect(canvas().frame.tiles, isNotEmpty);
    tester.view.physicalSize = const Size(800, 820);
    await tester.pump();
    expect(canvas().frame.tiles, isEmpty);
    await exportTo(tester, 'Opening.png');
    final image = await decode(tester, '${root.path}/Opening.png');
    expect((image.$1, image.$2), (2360, 1640));
    expect(pixelAt(image, 2140, 820), 0x202020);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('What’s on screen saves the canvas at twice its size without any controls', (tester) async {
    await open(tester);
    const from = Offset(500, 410), to = Offset(700, 410);
    await path(tester, [from, const Offset(600, 412), to]);
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    final lasso = Rect.fromPoints(from, to).inflate(20);
    await path(tester, [lasso.topLeft, lasso.topRight, lasso.bottomRight, lasso.bottomLeft, lasso.topLeft.translate(0, 1)]);
    expect(core.selectionCount(), 1, reason: 'the screen shows a selection box and handles');

    place = (name) => '${root.path}/$name';
    await openSheet(tester);
    expect(find.text('Notes.png · 2,360 × 1,640 px'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await finish(tester, 'Exported Notes.png');

    expect(picks, ['Notes.png']);
    expect(find.byType(CanvasToast), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(saved?.exportFormat, ExportFormat.png);
    expect(saved?.exportDirectory, root.path);
    final bytes = File('${root.path}/Notes.png').readAsBytesSync();
    final (width, height, rgba) = (await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(bytes);
      final image = (await codec.getNextFrame()).image;
      final data = (await image.toByteData())!;
      return (image.width, image.height, data);
    }))!;
    expect((width, height), (2360, 1640));

    int pixel(int x, int y) {
      final i = (y * width + x) * 4;
      return rgba.getUint8(i) << 16 | rgba.getUint8(i + 1) << 8 | rgba.getUint8(i + 2);
    }

    final paper = pixel(4, 4);
    final ink = Rect.fromPoints(from * 2, to * 2).inflate(40);
    var stray = 0, inked = 0, selection = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final p = pixel(x, y);
        if (p == selectionColor.toARGB32() & 0xffffff) selection++;
        if (ink.contains(Offset(x.toDouble(), y.toDouble()))) {
          if (p == 0x202020) inked++;
        } else if (p != paper) {
          stray++;
        }
      }
    }
    expect(inked, greaterThan(200), reason: 'the selected stroke is in the image');
    expect(selection, 0, reason: 'no selection box or handles');
    expect(stray, 0, reason: 'no dock, top bar, minimap, gauge or inspector; only paper away from the ink');
    expect(File(canvasPath).readAsBytesSync(), original, reason: 'the open canvas file is untouched');
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a pinned website and a pinned image are exported as their pictures alone, without title or shadow', (tester) async {
    await open(tester);
    final png = (await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const Color(0xFF3366CC), BlendMode.src);
      final image = await recorder.endRecording().toImage(400, 300);
      return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    }))!;
    const at = [400.0, 200.0, 400.0, 349.0];
    final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: at)!;
    expect(core.pinWeb(id: id, shown: at, png: png), isTrue);
    final ticket = core.beginAddImages(at: (1000, 400));
    final intake = await tester.runAsync(() => core.intakeBytes(bytes: png, budgetLeft: core.addBudget(ticket: ticket)));
    expect(core.addImages(ticket: ticket, items: [intake!.item!]).added, hasLength(1));
    await pumpUntil(tester, () => find.byType(EmbedPill).evaluate().length == 2, waitingFor: 'both pills');
    await openPill(tester, id);
    expect(find.byType(WebBar), findsOneWidget);
    expect(find.byType(EmbedTitle), findsOneWidget);
    await openSheet(tester);
    await exportTo(tester, 'Notes.png');
    final image = await decode(tester, '${root.path}/Notes.png');
    final paper = pixelAt(image, 4, 4);
    final pictures = [
      for (final embed in core.frame(width: _size.width, height: _size.height, frameIntervalUs: BigInt.zero).pinnedEmbeds)
        embed.pictureRect,
    ];
    var outside = 0, inside = 0;
    for (var y = 0; y < image.$2; y += 3) {
      for (var x = 0; x < image.$1; x += 3) {
        final point = Offset(x / 2, y / 2);
        if (pictures.any((picture) => picture.deflate(1).contains(point))) {
          if (pixelAt(image, x, y) != 0x3366CC) inside++;
        } else if (!pictures.any((picture) => picture.inflate(1).contains(point)) && pixelAt(image, x, y) != paper) {
          outside++;
        }
      }
    }
    expect((outside, inside), (0, 0));
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a Canvelis file is a separate copy and the open canvas is never written over', (tester) async {
    await open(tester);
    await path(tester, [const Offset(500, 300), const Offset(600, 320), const Offset(700, 300)]);
    await path(tester, [const Offset(500, 500), const Offset(600, 520), const Offset(700, 500)]);

    place = (_) => canvasPath;
    await openSheet(tester);
    await chooseCanvelisFile(tester);
    expect(find.byKey(const ValueKey('export-range')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await finish(tester, 'Notes.cnvl was not saved. Choose a different file name.');
    expect(File(canvasPath).readAsBytesSync(), original);

    place = (_) => '${root.path}/Notes copy.cnvl';
    await tester.tap(find.text('Try again'));
    await finish(tester, 'Exported Notes copy.cnvl');
    expect(File(canvasPath).readAsBytesSync(), original);

    final before = core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.length;
    final originalId = await tester.runAsync(() => core.openDocument(bytes: original));
    final copyId = await tester.runAsync(
        () => core.openDocument(bytes: File('${root.path}/Notes copy.cnvl').readAsBytesSync()));
    expect(copyId, isNot(originalId), reason: 'the copy has its own canvas ID');
    expect(core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.length, before, reason: 'the copy holds every stroke');
    expect(before, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a page canvas exports every page as a PDF the size of the paper', (tester) async {
    await open(tester, pages: 2);
    await path(tester, [const Offset(550, 400), const Offset(590, 430), const Offset(630, 400)]);
    await openSheet(tester);
    expect(find.text('PDF'), findsOneWidget, reason: 'page canvases open on PDF');
    expect(find.text('All pages'), findsOneWidget);
    expect(find.text('Notes.pdf'), findsOneWidget);
    await exportTo(tester, 'Notes.pdf');
    expect(saved?.exportFormat, ExportFormat.pdf);
    expect(saved?.exportRange, ExportRange.allPages);

    final text = String.fromCharCodes(File('${root.path}/Notes.pdf').readAsBytesSync());
    expect(text, startsWith('%PDF-1.4'));
    expect(text, endsWith('%%EOF\n'));
    expect(RegExp(r'/MediaBox \[0 0 595.276 841.89\]').allMatches(text).length, 2);
    expect(text, contains('/Count 2'));
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('the screen of a page canvas has a white desk, page edges and no shadows in a dark theme',
      (tester) async {
    await open(tester, pages: 1);
    await path(tester, [const Offset(550, 400), const Offset(590, 430), const Offset(630, 400)]);
    await openSheet(tester);
    await choose(tester, 'format', 'Image (PNG)');
    await choose(tester, 'range', 'What’s on screen');
    expect(find.text('Notes.png · 2,360 × 1,640 px'), findsOneWidget);
    await exportTo(tester, 'Screen.png');

    final image = await decode(tester, '${root.path}/Screen.png');
    final (width, height, _) = image;
    expect((width, height), (2360, 1640));
    expect(pixelAt(image, 4, 4), 0xFFFFFF, reason: 'the desk is plain white, not the dark theme desk');
    final x = width ~/ 2;
    var edge = -1;
    for (var y = height - 1; y > 0; y--) {
      if (pixelAt(image, x, y) != 0xFFFFFF) {
        edge = y;
        break;
      }
    }
    expect(edge, greaterThan(height ~/ 2), reason: 'the page edge shows on white');
    final below = pixelAt(image, x, edge);
    expect(below & 0xFF, greaterThan((below >> 16) + 4),
        reason: 'the lowest mark is the blue-gray page edge, not a gray shadow');
    for (var y = edge + 1; y < math.min(edge + 8, height); y++) {
      expect(pixelAt(image, x, y), 0xFFFFFF, reason: 'no shadow under the page');
    }
    var inked = 0;
    for (var y = 780; y < 880; y++) {
      for (var xx = 1080; xx < 1280; xx++) {
        if (pixelAt(image, xx, y) == 0x202020) inked++;
      }
    }
    expect(inked, greaterThan(100));
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('All pages as an image stacks the pages on white at the surveyed size', (tester) async {
    await open(tester, pages: 2);
    await path(tester, [const Offset(550, 400), const Offset(590, 430), const Offset(630, 400)]);
    await openSheet(tester);
    await choose(tester, 'format', 'Image (PNG)');
    final line = tester.widget<Text>(find.textContaining('Notes.png · ')).data!;
    final size = RegExp(r'([\d,]+) × ([\d,]+) px').firstMatch(line)!;
    final expected = (int.parse(size.group(1)!.replaceAll(',', '')), int.parse(size.group(2)!.replaceAll(',', '')));
    await exportTo(tester, 'Pages.png');
    final image = await decode(tester, '${root.path}/Pages.png');
    expect((image.$1, image.$2), expected);
    expect(image.$2, greaterThan(image.$1 * 2), reason: 'two A4 pages one above the other');
    var inked = 0;
    for (var y = 0; y < image.$2 ~/ 2; y++) {
      for (var x = 0; x < image.$1; x += 2) {
        if (pixelAt(image, x, y) == 0x202020) inked++;
      }
    }
    expect(inked, greaterThan(20), reason: 'the ink is on the first page');
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('Whole canvas as an image frames every stroke with a margin', (tester) async {
    await open(tester);
    await path(tester, [const Offset(300, 200), const Offset(400, 220)]);
    await path(tester, [const Offset(800, 600), const Offset(900, 650)]);
    await openSheet(tester);
    await choose(tester, 'range', 'Whole canvas');
    expect(find.byKey(const ValueKey('export-note')), findsNothing);
    await exportTo(tester, 'Whole.png');
    final image = await decode(tester, '${root.path}/Whole.png');
    final (width, height, _) = image;
    final paper = pixelAt(image, 2, 2);
    var top = height, bottom = 0, left = width, right = 0;
    for (var y = 0; y < height; y += 2) {
      for (var x = 0; x < width; x += 2) {
        if (pixelAt(image, x, y) == 0x202020) {
          top = math.min(top, y);
          bottom = math.max(bottom, y);
          left = math.min(left, x);
          right = math.max(right, x);
        }
      }
    }
    expect(paper, isNot(0x202020));
    expect(left, greaterThan(20));
    expect(top, greaterThan(20));
    expect(width - right, greaterThan(20));
    expect(height - bottom, greaterThan(20));
    expect(right - left, greaterThan(width * 0.8), reason: 'the ink fills the frame but for the margin');
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('run records are a separate button outside release builds', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('More'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.byKey(const ValueKey('inspector-section-view')));
    await tester.pump();
    expect(find.widgetWithText(OutlinedButton, 'Export'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Export run records'), kReleaseMode ? findsNothing : findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('saving an export remembers the folder across reopen and ignores deleted folders',
      (tester) async {
    final exportsDir = Directory('${root.path}/exports')..createSync();
    expect(existingDirectory(null), isNull);
    expect(existingDirectory(''), isNull);
    expect(existingDirectory(exportsDir.path), exportsDir.path);
    expect(existingDirectory('${root.path}/missing'), isNull);

    await open(tester);
    await path(tester, [const Offset(500, 410), const Offset(620, 412)]);
    place = (name) => '${exportsDir.path}/$name';
    await openSheet(tester);
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await finish(tester, 'Exported Notes.png');

    expect(initialDirs, [isNull]);
    expect(saved?.exportDirectory, exportsDir.path);

    await open(tester, initialSettings: saved);
    await path(tester, [const Offset(500, 410), const Offset(620, 412)]);
    await openSheet(tester);
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await finish(tester, 'Exported Notes.png');

    expect(initialDirs, [isNull, exportsDir.path]);
    exportsDir.deleteSync(recursive: true);
    expect(existingDirectory(saved?.exportDirectory), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('exports valid SVG for both infinite and multi-page canvases without altering the open file',
      (tester) async {
    await open(tester);
    await path(tester, [const Offset(450, 350), const Offset(600, 380)]);
    await openSheet(tester);
    await choose(tester, 'format', 'SVG');
    expect(find.text('Notes.svg'), findsOneWidget);
    await exportTo(tester, 'Notes.svg');
    final infiniteSvg = utf8.decode(File('${root.path}/Notes.svg').readAsBytesSync());
    expect(infiniteSvg, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
    expect(infiniteSvg, contains('<svg '));
    expect(infiniteSvg, contains('viewBox="0 0 1180 820"'));
    expect(infiniteSvg, contains('<path '));
    expect(File(canvasPath).readAsBytesSync(), original);

    await open(tester, pages: 2);
    await path(tester, [const Offset(550, 400), const Offset(590, 430), const Offset(630, 400)]);
    await openSheet(tester);
    await choose(tester, 'format', 'SVG');
    await exportTo(tester, 'Pages.svg');
    final pagedSvg = utf8.decode(File('${root.path}/Pages.svg').readAsBytesSync());
    expect(pagedSvg, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
    expect(pagedSvg, contains('<svg '));
    expect(pagedSvg, contains('transform="translate('));
    expect(pagedSvg, contains('<path '));
    expect(File(canvasPath).readAsBytesSync(), original);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a page canvas exports a custom Pages range to separate PDF pages, SVG, and PNG', (tester) async {
    await open(tester, pages: 4);
    await path(tester, [const Offset(550, 400), const Offset(630, 400)]);
    core.jumpToPage(index: 1, fitMode: 1);
    await tester.pump();
    await path(tester, [const Offset(550, 420), const Offset(630, 420)]);

    await openSheet(tester);
    expect(find.text('All pages'), findsOneWidget);
    await choose(tester, 'range', 'Pages');
    await tester.enterText(find.byKey(const ValueKey('export-page-from')), '2');
    await tester.enterText(find.byKey(const ValueKey('export-page-to')), '3');
    await tester.pump();
    await pumpUntilExportReady(tester);
    expect(find.text('Notes.pdf · 2 pages (2–3)'), findsOneWidget);
    await exportTo(tester, 'Pages23.pdf');

    final pdfText = String.fromCharCodes(File('${root.path}/Pages23.pdf').readAsBytesSync());
    expect(pdfText, contains('/Count 2'));
    expect(RegExp(r'/MediaBox \[0 0 595.276 841.89\]').allMatches(pdfText).length, 2);

    await openSheet(tester);
    await choose(tester, 'format', 'SVG');
    await tester.enterText(find.byKey(const ValueKey('export-page-from')), '2');
    await tester.enterText(find.byKey(const ValueKey('export-page-to')), '3');
    await tester.pump();
    await pumpUntilExportReady(tester);
    expect(find.text('Notes.svg · 2 pages (2–3)'), findsOneWidget);
    await exportTo(tester, 'Pages23.svg');
    final svgText = utf8.decode(File('${root.path}/Pages23.svg').readAsBytesSync());
    expect(svgText, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
    expect(svgText, contains('<path '));

    await openSheet(tester);
    await choose(tester, 'format', 'Image (PNG)');
    await tester.enterText(find.byKey(const ValueKey('export-page-from')), '2');
    await tester.enterText(find.byKey(const ValueKey('export-page-to')), '3');
    await tester.pump();
    await pumpUntilExportReady(tester);
    await exportTo(tester, 'Pages23.png');
    final pngImage = await decode(tester, '${root.path}/Pages23.png');
    expect(pngImage.$2, greaterThan(pngImage.$1 * 2));
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}


Iterable<String> _pdfPageContent(Uint8List bytes) sync* {
  final pdf = latin1.decode(bytes);
  for (final page in RegExp(r'/Contents (\d+) 0 R').allMatches(pdf)) {
    final id = page.group(1);
    final stream = RegExp(
      '(?:^|\n)$id 0 obj\n' r'<<\s+/Length (\d+) /Filter /FlateDecode >>\nstream\n',
    ).firstMatch(pdf)!;
    final length = int.parse(stream.group(1)!);
    yield latin1.decode(ZLibDecoder().convert(bytes.sublist(stream.end, stream.end + length)));
  }
}

void _expectRect(Rect actual, Rect expected, {required String reason}) {
  for (final (a, b) in [
    (actual.left, expected.left), (actual.top, expected.top),
    (actual.right, expected.right), (actual.bottom, expected.bottom),
  ]) {
    expect(a, closeTo(b, 1), reason: reason);
  }
}

void _embedExportComparison() {
  for (final kind in core.SpaceKind.values) {
    test('Embed exports match the canvas placement and ink order on ${kind.name}', () async {
      const size = Size(800, 600);
      const imagePath = 'test/fixtures/embeds/clean/1x1.png';
      final pages = kind == core.SpaceKind.pages;
      core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: kind).toNewCanvasConfig());
      final pictures = FlutterPresenter(
        screenUpload: ScreenUpload(const BridgeCompositor(preferGpu: false)),
      )..viewport = size;
      addTearDown(pictures.dispose);
      core.FrameOut frame() {
        final out = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(16667));
        pictures.update(out);
        return out;
      }

      Rect rect(List<double> values) => Rect.fromLTWH(values[0], values[1], values[2], values[3]);

      frame();
      if (pages) core.addPage(afterActive: true);
      final pagePositions = <(Rect, Rect)>[];
      for (var i = 0; i < (pages ? 2 : 1); i++) {
        if (pages) expect(core.jumpToPage(index: i, fitMode: 1), isTrue);
        frame();
        final x = 370.0 + i * 70;
        await AddImages(at: (x, 300)).run([imagePath]);
        final placed = frame();
        final sheet = pages ? placed.pages.singleWhere((page) => page.pageNumber == i + 1) : null;
        final embed = rect((sheet?.pinnedEmbeds ?? placed.pinnedEmbeds).single.rect);
        if (sheet != null) {
          final r = sheet.rectScreen;
          pagePositions.add((Rect.fromLTRB(r[0], r[1], r[2], r[3]), embed));
        }

        core.setTool(tool: core.Tool.draw);
        core.setPenStyle(color: 0xffff0000, widthPx: 8);
        final center = embed.center;
        core.pointerDown(id: BigInt.one, x: center.dx - 14, y: center.dy, tUs: BigInt.zero);
        for (var step = 1; step <= 7; step++) {
          core.pointerMove(id: BigInt.one, x: center.dx - 14 + 4 * step, y: center.dy,
              tUs: BigInt.from(step * 8000));
        }
        core.pointerUp(id: BigInt.one, tUs: BigInt.from(64000));
        frame();
      }
      if (pages) core.jumpToPage(index: 0, fitMode: 1);
      frame();
      await AddImages(at: (600, 300), onAdded: (ids) {
        expect(core.floatEmbed(id: ids.single), isTrue);
      }).run([imagePath]);

      final shown = frame();
      final visible = pages ? shown.pages.firstWhere((page) => page.pageNumber == 1).pinnedEmbeds.single
          : shown.pinnedEmbeds.single;
      if (!pages) {
        final ready = Completer<void>();
        pictures.embeds.onChanged = ready.complete;
        if (pictures.embeds.lookup(visible.assetId, rect(visible.rect).longestSide, 1) == null) {
          await ready.future.timeout(const Duration(seconds: 20));
        }
        pictures.embeds.onChanged = null;
      }
      final snapshot = core.exportSnapshot(viewportW: size.width, viewportH: size.height);
      final export = CanvasExport(
        snapshot: snapshot, pages: pages, overlap: HighlighterOverlap.blend,
        screenPng: () => screenPng(pictures, shown, size),
      );
      final asset = core.imageAssetBytes(assetId: visible.assetId)!;
      for (final range in ExportRange.ready.where((range) => range.fits(pages: pages))) {
        final geometry = await core.exportGeometry(
          snapshot: snapshot, range: geo.ExportRange.values.byName(range.name),
          pageFrom: 2, pageTo: 2, unit: geo.ExportUnit.px,
        );
        final expected = switch (range) {
          ExportRange.screen => [rect(visible.rect)],
          ExportRange.wholeCanvas => [
            Rect.fromLTRB(24, 24, geometry.stackWidth - 24, geometry.stackHeight - 24),
          ],
          ExportRange.allPages || ExportRange.pageRange => [
            for (final (i, page) in geometry.pages.indexed)
              _pageLocalEmbed(pagePositions[range == ExportRange.pageRange ? 1 : i], page.width),
          ],
        };
        expect(geometry.pages, hasLength(range == ExportRange.allPages ? 2 : 1), reason: range.name);
        for (final (i, page) in geometry.pages.indexed) {
          final embed = page.embeds.single;
          expect(embed.assetId, visible.assetId);
          _expectRect(Rect.fromLTRB(embed.left, embed.top, embed.right, embed.bottom), expected[i], reason: range.name);
        }

        for (final format in [ExportFormat.png, ExportFormat.pdf, ExportFormat.svg]) {
          final reason = '${format.name} ${range.name}';
          final bytes = await export.bytes(ExportChoice(format, range, pageFrom: 2, pageTo: 2));
          switch (format) {
            case ExportFormat.png:
              final codec = await ui.instantiateImageCodec(bytes);
              final image = (await codec.getNextFrame()).image;
              try {
                final rgba = (await image.toByteData())!;
                final scale = image.width / geometry.stackWidth;
                for (final (i, page) in geometry.pages.indexed) {
                  final target = expected[i].shift(Offset(page.left, page.top));
                  var left = image.width, top = image.height, right = -1, bottom = -1;
                  for (var y = (page.top * scale).round();
                      y < math.min(image.height, ((page.top + page.height) * scale).round()); y++) {
                    for (var x = 0; x < image.width; x++) {
                      if (_pixelAtRgba(rgba, image.width, x, y) != 0x17416c) continue;
                      left = math.min(left, x);
                      top = math.min(top, y);
                      right = math.max(right, x);
                      bottom = math.max(bottom, y);
                    }
                  }
                  expect(right, greaterThan(left), reason: reason);
                  _expectRect(Rect.fromLTRB(left / scale, top / scale, (right + 1) / scale, (bottom + 1) / scale),
                      target, reason: reason);
                  expect(_pixelAtRgba(rgba, image.width, (target.center.dx * scale).floor(),
                      (target.center.dy * scale).floor()), 0xff0000, reason: reason);
                }
              } finally {
                image.dispose();
                codec.dispose();
              }
            case ExportFormat.pdf:
              final contents = _pdfPageContent(bytes).toList();
              expect(contents, hasLength(expected.length), reason: reason);
              expect(latin1.decode(bytes), contains('/Subtype /Image'), reason: reason);
              for (final (i, content) in contents.indexed) {
                final placement = RegExp(r'(\S+) 0 0 (\S+) (\S+) (\S+) cm /Im\d+ Do Q').allMatches(content).single;
                final [width, negativeHeight, left, bottom] = [
                  for (var group = 1; group <= 4; group++) double.parse(placement.group(group)!) / 0.75,
                ];
                _expectRect(Rect.fromLTWH(left, bottom + negativeHeight, width, -negativeHeight),
                    expected[i], reason: reason);
                expect(content.indexOf('1 0 0 rg'), greaterThan(placement.end), reason: reason);
              }
            case ExportFormat.svg:
              final svg = utf8.decode(bytes);
              expect(svg, contains('href="data:image/png;base64,${base64Encode(asset)}"'), reason: reason);
              final placements = RegExp(r'<use href="#embed-\d+" transform="matrix\((\S+) 0 0 (\S+) (\S+) (\S+)\)"')
                  .allMatches(svg).toList();
              expect(placements, hasLength(expected.length), reason: reason);
              for (final (i, placement) in placements.indexed) {
                final [width, height, left, top] = [
                  for (var group = 1; group <= 4; group++) double.parse(placement.group(group)!),
                ];
                _expectRect(Rect.fromLTWH(left, top, width, height), expected[i], reason: reason);
                final end = i + 1 == placements.length ? svg.length : placements[i + 1].start;
                expect(svg.substring(placement.end, end), contains('fill="#ff0000"'), reason: reason);
              }
            case ExportFormat.canvelis:
              fail('Canvelis exports are checked by reopening the full document');
          }
        }
      }

      final id = Uint8List(16);
      final before = await core.saveDocument(canvasId: id);
      final copy = await export.bytes(const ExportChoice(ExportFormat.canvelis, ExportRange.screen));
      core.newCanvas();
      await core.openDocument(bytes: copy);
      expect(core.listEmbeds().where((embed) => embed.floating), hasLength(1));
      expect(core.listEmbeds().where((embed) => !embed.floating), hasLength(pages ? 2 : 1));
      expect(await core.saveDocument(canvasId: id), orderedEquals(before));
    });
  }
}

int _pixelAtRgba(ByteData rgba, int width, int x, int y) {
  final i = (y * width + x) * 4;
  return rgba.getUint8(i) << 16 | rgba.getUint8(i + 1) << 8 | rgba.getUint8(i + 2);
}

Rect _pageLocalEmbed((Rect, Rect) position, double pageWidth) {
  final (sheet, embed) = position;
  final scale = pageWidth / sheet.width;
  return Rect.fromLTWH(
    (embed.left - sheet.left) * scale, (embed.top - sheet.top) * scale,
    embed.width * scale, embed.height * scale,
  );
}
