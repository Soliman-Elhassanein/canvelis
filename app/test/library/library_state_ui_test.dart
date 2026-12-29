import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/canvases/preview.dart' show previewImage;
import 'package:canvelis/screens/desktop_window.dart';
import 'package:canvelis/screens/library_results.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

Future<void> _onLinux(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

class _ControlledPreviewCache extends PreviewCache {
  _ControlledPreviewCache({required String cacheDirectory})
      : super(cacheDirectory: cacheDirectory);

  Completer<void>? gate;
  final Set<String> finishedPaths = {};

  @override
  Future<PreviewResult> getPreview(
    String canvasPath, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    String? title,
  }) async {
    final pending = gate;
    if (pending != null) {
      await pending.future;
    }
    final result = await super.getPreview(
      canvasPath,
      overlap: overlap,
      title: title,
    );
    finishedPaths.add(canvasPath);
    return result;
  }
}

String _formatModified(DateTime dt) {
  final local = dt.toLocal();
  final y = local.year.toString().padLeft(4, '0');
  final m = local.month.toString().padLeft(2, '0');
  final d = local.day.toString().padLeft(2, '0');
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  return '$y-$m-$d $hh:$mm';
}

Future<void> _writeStrokeCanvas(String path, {required List<int> id, required DateTime modified}) async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1000, height: 1200, frameIntervalUs: BigInt.from(16_667));
  core.pointerDown(id: BigInt.one, x: 180, y: 240, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: 520, y: 440, tUs: BigInt.from(1000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
  final bytes = await core.saveDocument(canvasId: id);
  final file = File(path)..writeAsBytesSync(bytes, flush: true);
  file.setLastModifiedSync(modified);
}

Future<void> _writeTwoPageCanvas(String path, {required List<int> id, required DateTime modified}) async {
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
  final bytes = await core.saveDocument(canvasId: id);
  final file = File(path)..writeAsBytesSync(bytes, flush: true);
  file.setLastModifiedSync(modified);
}

Future<void> _writeBlankInfiniteCanvas(String path, {required List<int> id, required DateTime modified}) async {
  core.newConfiguredCanvas(
    config: const core.NewCanvasConfig(
      spaceKind: core.SpaceKind.infinite,
      pageWidthMm: 210,
      pageHeightMm: 297,
      infiniteZoom: true,
      defaultPaper: core.PaperSpecOut(
        pattern: core.PaperPattern.blank,
        paperColor: 0xFFFFFFFF,
        basePattern: core.PaperPattern.blank,
        spacingMm: 8.0,
        marginEnabled: false,
        marginMm: 25.0,
        lineColor: 0xFFCBD5E1,
        imageCoverFit: false,
      ),
      cover: core.CoverSpecOut(hasCover: false, builtInDesign: 0, showTitle: false),
      assets: [],
    ),
  );
  final bytes = await core.saveDocument(canvasId: id);
  final file = File(path)..writeAsBytesSync(bytes, flush: true);
  file.setLastModifiedSync(modified);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory folder;
  late Directory cacheDir;
  late Map<String, DateTime> times;
  late Map<String, String> paths;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-lib-state-');
    folder = Directory('${root.path}/canvases')..createSync();
    cacheDir = Directory('${root.path}/cache')..createSync();
    times = {
      'Canvas Infinite': DateTime(2026, 6, 15, 10, 35),
      'Canvas Pages': DateTime(2026, 6, 15, 10, 34),
      'Canvas Blank': DateTime(2026, 6, 15, 10, 33),
      'Canvas Corrupt': DateTime(2026, 6, 15, 10, 32),
      'Canvas Locked': DateTime(2026, 6, 15, 10, 31),
      'Canvas Newer': DateTime(2026, 6, 15, 10, 30),
    };
    paths = {
      for (final title in times.keys) title: '${folder.path}/$title.cnvl',
    };

    await _writeStrokeCanvas(
      paths['Canvas Infinite']!,
      id: List<int>.filled(16, 0)..[15] = 1,
      modified: times['Canvas Infinite']!,
    );
    await _writeTwoPageCanvas(
      paths['Canvas Pages']!,
      id: List<int>.filled(16, 0)..[15] = 2,
      modified: times['Canvas Pages']!,
    );
    await _writeBlankInfiniteCanvas(
      paths['Canvas Blank']!,
      id: List<int>.filled(16, 0)..[15] = 3,
      modified: times['Canvas Blank']!,
    );
    File(paths['Canvas Corrupt']!)
      ..writeAsBytesSync(utf8.encode('corrupt'), flush: true)
      ..setLastModifiedSync(times['Canvas Corrupt']!);

    final validBytes = File(paths['Canvas Infinite']!).readAsBytesSync();
    final newerBytes = Uint8List.fromList(validBytes)
      ..[4] = 99
      ..[5] = 0;
    File(paths['Canvas Newer']!)
      ..writeAsBytesSync(newerBytes, flush: true)
      ..setLastModifiedSync(times['Canvas Newer']!);

    File(paths['Canvas Locked']!)
      ..writeAsBytesSync([1, 2, 3], flush: true)
      ..setLastModifiedSync(times['Canvas Locked']!);
    final chmod = await Process.run('chmod', ['000', paths['Canvas Locked']!]);
    expect(chmod.exitCode, 0);

    addTearDown(() async {
      await Process.run('chmod', ['600', paths['Canvas Locked']!]);
      if (root.existsSync()) await root.delete(recursive: true);
    });
  });

  Widget wrapTheme(bool dark, Widget child) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
        home: child,
      );

  Future<void> checkPopupMenu(WidgetTester tester, String title, {required bool expectOpen}) async {
    await tester.tap(find.byTooltip('More actions for $title'));
    await pumpUntilFound(tester, find.text('Rename canvas'));
    await _settle(tester);
    expect(find.text('Open'), expectOpen ? findsOneWidget : findsNothing, reason: 'Open menu item for $title');
    await tester.tapAt(const Offset(4, 4));
    await pumpUntilGone(tester, find.text('Rename canvas'));
    await _settle(tester);
  }

  Future<void> checkDialog(
    WidgetTester tester, {
    required Finder target,
    required String heading,
    required String message,
  }) async {
    await tester.tap(target);
    await pumpUntilFound(tester, find.text(heading));
    expect(find.text(heading), findsOneWidget);
    expect(find.text(message), findsOneWidget);
    await tester.tap(find.text('OK'));
    await pumpUntilGone(tester, find.text(heading));
    await _settle(tester);
  }

  testWidgets('grid states match table in light and dark themes', (tester) => _onLinux(() async {
    final semantics = tester.ensureSemantics();
    try {
      for (final dark in [false, true]) {
        final t = dark ? BrandTokens.dark : BrandTokens.light;
        final gate = Completer<void>();
        final previews = _ControlledPreviewCache(cacheDirectory: '${cacheDir.path}/grid-$dark')..gate = gate;
        final opened = <String>[];
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 1200);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(wrapTheme(
          dark,
          CanvasesScreen(
            rootPath: folder.path,
            settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true),
            previewCache: previews,
            onOpenCanvas: (path, {origin}) async => opened.add(path),
            onNewCanvas: (_) async {},
            onOpenFile: () async {},
            onSettingsChanged: (s) async => s,
            onPickFolder: () async => null,
            onRootMissing: () {},
          ),
        ));
        await pumpUntilFound(tester, find.byKey(ValueKey('desk-sheet-${paths['Canvas Infinite']}')));
        await _settle(tester);

        Material cardMaterial(String title) {
          final sheet = find.byKey(ValueKey('desk-sheet-${paths[title]}'));
          return tester.widget<Material>(find.descendant(of: sheet, matching: find.byType(Material)).first);
        }

        Finder sheetOf(String title) => find.byKey(ValueKey('desk-sheet-${paths[title]}'));

        for (final title in ['Canvas Infinite', 'Canvas Pages', 'Canvas Blank']) {
          final mat = cardMaterial(title);
          final shape = mat.shape! as RoundedRectangleBorder;
          expect(mat.color, t.surface, reason: 'loading bg $title dark=$dark');
          expect(shape.side, BorderSide(color: t.line), reason: 'loading border $title dark=$dark');
          final mtimeText = tester.widget<Text>(
            find.descendant(of: sheetOf(title), matching: find.text(_formatModified(times[title]!))),
          );
          expect(mtimeText.style!.fontWeight, FontWeight.w400);
          expect(mtimeText.style!.color, t.graphite);
          expect(mtimeText.style!.fontSize, 12.5);
          expect(find.descendant(of: sheetOf(title), matching: find.byKey(const ValueKey('tile-page-badge'))), findsNothing);
          expect(find.descendant(of: sheetOf(title), matching: find.byKey(const ValueKey('tile-infinite-badge'))), findsNothing);
          expect(find.descendant(of: sheetOf(title), matching: find.byTooltip('Open $title')), findsOneWidget);
        }

        gate.complete();
        await pumpUntil(
          tester,
          () => previews.finishedPaths.length >= 3,
          waitingFor: 'grid previews dark=$dark',
        );
        await _settle(tester);

        for (final title in ['Canvas Infinite', 'Canvas Pages', 'Canvas Blank']) {
          final mat = cardMaterial(title);
          final shape = mat.shape! as RoundedRectangleBorder;
          expect(mat.color, t.surface, reason: 'loaded bg $title dark=$dark');
          expect(shape.side, BorderSide(color: t.line), reason: 'loaded border $title dark=$dark');
          await checkPopupMenu(tester, title, expectOpen: true);
          opened.clear();
          await tester.tap(find.descendant(of: sheetOf(title), matching: find.byTooltip('Open $title')));
          await _settle(tester);
          expect(opened, [paths[title]], reason: 'tap opens $title dark=$dark');
        }

        final infImage = tester.widget<Image>(find.descendant(of: sheetOf('Canvas Infinite'), matching: find.byType(Image)));
        expect(infImage.fit, BoxFit.contain);
        final infBadge = find.descendant(of: sheetOf('Canvas Infinite'), matching: find.byKey(const ValueKey('tile-infinite-badge')));
        expect(infBadge, findsOneWidget);
        final infIcon = tester.widget<Icon>(find.descendant(of: infBadge, matching: find.byType(Icon)));
        expect(infIcon.icon, Icons.all_inclusive);
        expect(infIcon.size, 11);
        expect(infIcon.color, t.ink);
        expect(infIcon.semanticLabel, 'Infinite space');

        final pagesBadge = find.descendant(of: sheetOf('Canvas Pages'), matching: find.byKey(const ValueKey('tile-page-badge')));
        expect(pagesBadge, findsOneWidget);
        final pagesIcon = tester.widget<Icon>(find.descendant(of: pagesBadge, matching: find.byType(Icon)));
        expect(pagesIcon.icon, Icons.description_outlined);
        expect(pagesIcon.size, 11);
        expect(pagesIcon.color, t.ink);
        expect(pagesIcon.semanticLabel, '2 pages');
        final pagesCount = tester.widget<Text>(find.descendant(of: pagesBadge, matching: find.text('2')));
        expect(pagesCount.style!.fontSize, 10.5);
        expect(pagesCount.style!.fontWeight, FontWeight.w700);
        expect(pagesCount.style!.color, t.ink);

        expect(find.descendant(of: sheetOf('Canvas Blank'), matching: find.byType(Image)), findsNothing);
        final blankBadge = find.descendant(of: sheetOf('Canvas Blank'), matching: find.byKey(const ValueKey('tile-infinite-badge')));
        expect(blankBadge, findsOneWidget);
        expect(tester.widget<Icon>(find.descendant(of: blankBadge, matching: find.byType(Icon))).semanticLabel, 'Infinite space');

        final corruptSpecs = [
          (
            title: 'Canvas Corrupt',
            label: 'Corrupt',
            icon: Icons.broken_image_outlined,
            color: t.danger,
            weight: FontWeight.w600,
            side: BorderSide(color: t.danger),
            heading: 'Corrupt canvas',
            message: 'This .cnvl file could not be read. Your file was not modified.',
          ),
          (
            title: 'Canvas Locked',
            label: "Can't access",
            icon: Icons.lock_outline,
            color: t.danger,
            weight: FontWeight.w600,
            side: BorderSide(color: t.danger),
            heading: "Can't access canvas",
            message: 'no permission',
          ),
          (
            title: 'Canvas Newer',
            label: 'Newer version',
            icon: Icons.update,
            color: t.graphite,
            weight: FontWeight.w400,
            side: BorderSide(color: t.line),
            heading: 'Made with a newer version',
            message: 'Update Canvelis before opening this canvas. Your file was not modified.',
          ),
        ];

        for (final spec in corruptSpecs) {
          final sheet = sheetOf(spec.title);
          final mat = cardMaterial(spec.title);
          final shape = mat.shape! as RoundedRectangleBorder;
          expect(mat.color, t.surface, reason: '${spec.title} bg dark=$dark');
          expect(shape.side, spec.side, reason: '${spec.title} border dark=$dark');
          final subtitle = tester.widget<Text>(find.descendant(of: sheet, matching: find.text(spec.label)));
          expect(subtitle.style!.color, spec.color, reason: '${spec.title} label color dark=$dark');
          expect(subtitle.style!.fontWeight, spec.weight, reason: '${spec.title} label weight dark=$dark');
          expect(subtitle.style!.fontSize, 12.5);
          final icon = tester.widget<Icon>(find.descendant(of: sheet, matching: find.byIcon(spec.icon)));
          expect(icon.size, 28);
          expect(icon.color, spec.color);
          expect(icon.semanticLabel, isNull);
          expect(find.descendant(of: sheet, matching: find.byKey(const ValueKey('tile-page-badge'))), findsNothing);
          expect(find.descendant(of: sheet, matching: find.byKey(const ValueKey('tile-infinite-badge'))), findsNothing);
          expect(find.descendant(of: sheet, matching: find.byTooltip('Open ${spec.title}')), findsOneWidget);
          expect(find.bySemanticsLabel('Canvas ${spec.title}, ${spec.label}'), findsOneWidget);
          await checkPopupMenu(tester, spec.title, expectOpen: false);
          opened.clear();
          await checkDialog(
            tester,
            target: find.descendant(of: sheet, matching: find.byTooltip('Open ${spec.title}')),
            heading: spec.heading,
            message: spec.message,
          );
          expect(opened, isEmpty);
        }

        await tester.pumpWidget(const SizedBox.shrink());
      }
    } finally {
      semantics.dispose();
    }
  }));

  testWidgets('search rows highlight names and open the selected canvas in light and dark themes', (tester) => _onLinux(() async {
    final semantics = tester.ensureSemantics();
    try {
      for (final dark in [false, true]) {
        final t = dark ? BrandTokens.dark : BrandTokens.light;
        final previews = _ControlledPreviewCache(cacheDirectory: '${cacheDir.path}/list-$dark');
        final opened = <String>[];
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1280, 1200);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(wrapTheme(
          dark,
          DesktopWindow(child: CanvasesScreen(
            rootPath: folder.path,
            settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true),
            previewCache: previews,
            onOpenCanvas: (path, {origin}) async => opened.add(path),
            onNewCanvas: (_) async {},
            onOpenFile: () async {},
            onSettingsChanged: (s) async => s,
            onPickFolder: () async => null,
            onRootMissing: () {},
          )),
        ));
        await pumpUntilFound(tester, find.byTooltip('Search'));
        final controls = find.descendant(of: find.byType(AppBar), matching: find.byType(DesktopWindowButtons));
        for (final width in [375.0, 820.0, 1280.0]) {
          tester.view.physicalSize = Size(width, 1200);
          await tester.pump();
          expect(controls, findsOneWidget);
          expect(find.byTooltip('Close window').hitTestable(), findsOneWidget);
          expect(find.byTooltip('Search').hitTestable(), findsOneWidget);
        }
        await tester.tap(find.byTooltip('Search'));
        await pumpUntilFound(tester, find.byType(TextField));
        expect(controls, findsOneWidget);
        await tester.enterText(find.byType(TextField), 'Canvas');
        await pumpUntilFound(tester, find.byType(LibraryRow));
        await _settle(tester);

        for (final title in paths.keys) {
          final row = find.byWidgetPredicate((w) => w is LibraryRow && w.hit.source == title);
          final hit = tester.widget<LibraryRow>(row).hit;
          expect(hit.source.substring(hit.start, hit.end), 'Canvas');
          expect(hit.entry.path, paths[title]);
          final label = tester.widget<Text>(find.descendant(of: row, matching: find.text('Canvas')));
          expect(label.style!.color, t.ink);
          final name = tester.widget<Text>(find.descendant(of: row, matching: find.text(title)));
          expect(name.textSpan!.toPlainText(), title);
          expect(name.style!.color, t.ink);
          expect(find.descendant(of: row, matching: find.byIcon(Icons.description_outlined)), findsOneWidget);
        }
        expect(tester.widgetList<LibraryRow>(find.byType(LibraryRow)).where((r) => r.selected), hasLength(1));
        await tester.tap(find.text('Canvas Pages'));
        await _settle(tester);
        expect(opened, [paths['Canvas Pages']]);
        expect(find.byType(LibraryRow), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    } finally {
      semantics.dispose();
    }
  }));

  testWidgets('empty infinite dotted paper reaches both edges of a wide thumbnail', (tester) async {
    final library = Directory('${root.path}/dotted')..createSync();
    final path = '${library.path}/Dots.cnvl';
    await tester.runAsync(() async {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      expect(core.setPaper(allPages: true, spec: const core.PaperSpecOut(
        pattern: core.PaperPattern.dotted,
        paperColor: 0xFFFFFFFF,
        basePattern: core.PaperPattern.dotted,
        spacingMm: 8,
        marginEnabled: false,
        marginMm: 25,
        lineColor: 0xFFCBD5E1,
        imageCoverFit: false,
      )), isNull);
      final bytes = await core.saveDocument(canvasId: List<int>.filled(16, 3));
      await File(path).writeAsBytes(bytes);
    });
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1.5;
    for (final width in [820, 375, 1440]) {
      final dark = width == 820;
      tester.view.physicalSize = Size(width * 1.5, 1800);
      await tester.pumpWidget(wrapTheme(dark, CanvasesScreen(
        key: UniqueKey(),
        rootPath: library.path,
        settings: DeviceSettings(canvasFolder: library.path, penPopupShown: true),
        previewCache: PreviewCache(cacheDirectory: cacheDir.path),
        onOpenCanvas: (path, {origin}) async {},
        onNewCanvas: (_) async {},
        onOpenFile: () async {},
        onSettingsChanged: (s) async => s,
        onPickFolder: () async => null,
        onRootMissing: () {},
      )));
      final sheet = find.byKey(ValueKey('desk-sheet-$path'));
      final raw = find.descendant(of: sheet, matching: find.byType(RawImage));
      await pumpUntil(tester, () => raw.evaluate().isNotEmpty && tester.widget<RawImage>(raw).image != null);
      expect(find.descendant(of: sheet, matching: find.byKey(const ValueKey('tile-infinite-badge'))), findsOneWidget);
      final boundary = tester.element(sheet).findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
      final box = tester.renderObject<RenderBox>(raw);
      final rect = box.localToGlobal(Offset.zero, ancestor: boundary) & box.size;
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final pixels = (await image.toByteData())!;
        final stride = image.width;
        image.dispose();
        for (final left in [rect.left + 8, rect.right - 48]) {
          final colors = <int>{};
          final mid = (rect.center.dy * 2).round();
          for (var y = mid - 80; y < mid + 80; y++) {
            for (var x = (left * 2).round(); x < left * 2 + 80; x++) {
              colors.add(pixels.getUint32((y * stride + x) * 4));
            }
          }
          expect(colors, contains(0xFFFFFFFF));
          expect(colors.length, greaterThan(1), reason: 'missing dots at x=$left dark=$dark');
        }
      });
    }
  });

  testWidgets('translucent infinite paper is painted once across the thumbnail', (tester) async {
    final preview = (await tester.runAsync(() async {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      expect(core.setPaper(allPages: true, spec: const core.PaperSpecOut(
        pattern: core.PaperPattern.blank,
        paperColor: 0x80000000,
        basePattern: core.PaperPattern.grid,
        spacingMm: 8,
        marginEnabled: false,
        marginMm: 25,
        lineColor: 0xFFCBD5E1,
        imageCoverFit: false,
      )), isNull);
      final bytes = await core.saveDocument(canvasId: List<int>.filled(16, 4));
      final file = await File('${folder.path}/Translucent.cnvl').writeAsBytes(bytes);
      return PreviewCache(cacheDirectory: cacheDir.path).getPreview(file.path);
    }))!;
    final key = GlobalKey();
    await tester.pumpWidget(wrapTheme(false, Center(child: RepaintBoundary(
      key: key,
      child: SizedBox(
        width: 241.5, height: 153.5,
        child: previewImage(preview, cacheWidth: 242),
      ),
    ))));
    final raw = find.descendant(of: find.byKey(key), matching: find.byType(RawImage));
    await pumpUntil(tester, () => tester.widget<RawImage>(raw).image != null);
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      for (final ratio in [1.0, 1.5, 2.625]) {
        final image = await boundary.toImage(pixelRatio: ratio);
        final pixels = (await image.toByteData())!;
        final row = (image.height ~/ 2) * image.width;
        final width = image.width;
        image.dispose();
        for (var x = 2; x < width - 2; x++) {
          expect(pixels.getUint8((row + x) * 4 + 3), 128, reason: 'x=$x ratio=$ratio');
        }
      }
    });
  });

  testWidgets('CanvasPreviewTile handles FolderEntryKind, PreviewStatus, and null pngBytes', (tester) async {
    for (final dark in [false, true]) {
      final t = dark ? BrandTokens.dark : BrandTokens.light;
      Future<void> pumpTile(FolderEntryKind kind, PreviewResult? preview) async {
        await tester.pumpWidget(wrapTheme(dark, Scaffold(body: Center(child: CanvasPreviewTile(kind: kind, preview: preview)))));
        await tester.pump();
      }

      await pumpTile(FolderEntryKind.corrupt, null);
      expect(tester.widget<Icon>(find.byIcon(Icons.broken_image_outlined)).color, t.danger);
      expect(find.byKey(const ValueKey('tile-page-badge')), findsNothing);

      await pumpTile(FolderEntryKind.cantAccess, null);
      expect(tester.widget<Icon>(find.byIcon(Icons.lock_outline)).color, t.danger);

      await pumpTile(FolderEntryKind.newerVersion, null);
      expect(tester.widget<Icon>(find.byIcon(Icons.update)).color, t.graphite);

      await pumpTile(
        FolderEntryKind.canvas,
        const PreviewResult(status: PreviewStatus.ready, spaceKind: core.SpaceKind.pages, pageCount: 3),
      );
      expect(find.byType(Image), findsNothing);
      expect(find.byKey(const ValueKey('tile-page-badge')), findsOneWidget);
      final pagesIcon = tester.widget<Icon>(find.byIcon(Icons.description_outlined));
      expect(pagesIcon.semanticLabel, '3 pages');

      await pumpTile(
        FolderEntryKind.canvas,
        const PreviewResult(status: PreviewStatus.blank, spaceKind: core.SpaceKind.infinite),
      );
      expect(find.byKey(const ValueKey('tile-infinite-badge')), findsOneWidget);
      expect(tester.widget<Text>(find.text('∞')).semanticsLabel, 'Infinite space');
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('create and setup actions share busy guard and fallback', (tester) => _onLinux(() async {
    final pendingCreate = Completer<void>();
    final pendingSetup = Completer<void>();
    final calls = <String>[];

    await tester.pumpWidget(wrapTheme(
      false,
      CanvasesScreen(
        rootPath: folder.path,
        settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true),
        previewCache: PreviewCache(cacheDirectory: '${cacheDir.path}/fab1'),
        onOpenCanvas: (_, {origin}) async {},
        onNewCanvas: (p) {
          calls.add('new:$p');
          return pendingCreate.future;
        },
        onSetupNewCanvas: (p) {
          calls.add('setup:$p');
          return pendingSetup.future;
        },
        onOpenFile: () async {},
        onSettingsChanged: (s) async => s,
        onPickFolder: () async => null,
        onRootMissing: () {},
      ),
    ));
    await pumpUntilFound(tester, find.text('New canvas'));

    await tester.tap(find.text('New canvas'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
    await tester.pump();
    expect(calls, ['new:${folder.path}']);
    pendingCreate.complete();
    await _settle(tester);

    await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
    await tester.pump();
    await tester.tap(find.text('New canvas'));
    await tester.pump();
    expect(calls, ['new:${folder.path}', 'setup:${folder.path}']);
    pendingSetup.complete();
    await _settle(tester);

    calls.clear();
    await tester.pumpWidget(wrapTheme(
      false,
      CanvasesScreen(
        rootPath: folder.path,
        settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true),
        previewCache: PreviewCache(cacheDirectory: '${cacheDir.path}/fab2'),
        onOpenCanvas: (_, {origin}) async {},
        onNewCanvas: (p) async => calls.add('fallback:$p'),
        onOpenFile: () async {},
        onSettingsChanged: (s) async => s,
        onPickFolder: () async => null,
        onRootMissing: () {},
      ),
    ));
    await pumpUntilFound(tester, find.byKey(const ValueKey('new-canvas-setup-button')));
    await tester.tap(find.byKey(const ValueKey('new-canvas-setup-button')));
    await _settle(tester);
    expect(calls, ['fallback:${folder.path}']);

    await tester.pumpWidget(const SizedBox.shrink());
  }));
}
