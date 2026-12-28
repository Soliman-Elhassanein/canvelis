import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/library_paths.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';

import '../support/pictures.dart';
import '../support/pump.dart';

const _paper = 0xFFB4E4CE;
const _ink = 0xFFD93025;

Future<void> _saveCanvas(File file, core.SpaceKind kind) async {
  final setup = CanvasSetupDefaults(spaceKind: kind, paperColor: _paper);
  core.newConfiguredCanvas(config: setup.toNewCanvasConfig());
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.zero);
  var area = const Rect.fromLTWH(0, 0, 1000, 1292);
  if (kind == core.SpaceKind.pages) {
    core.jumpToPage(index: 0, fitMode: 1);
    core.zoomAt(x: 500, y: 646, factor: 0.72);
    final frame = core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.zero);
    final r = frame.pages.single.rectScreen;
    area = Rect.fromLTRB(r[0], r[1], r[2], r[3]);
  }
  core.setTool(tool: core.Tool.draw);
  core.setPenStyle(color: _ink, widthPx: 64);
  for (final fraction in [0.1, 0.9]) {
    final y = area.top + area.height * fraction;
    inkLine(area.left + area.width * 0.25, y, area.left + area.width * 0.75, y);
    core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.zero);
  }
  if (kind == core.SpaceKind.infinite) {
    final id = (await addImages([await bandPng()], (500, 646))).single;
    expect(core.resizePinnedEmbed(id: id, rect: [200, 546, 600, 200], commit: true), isTrue);
  }
  await file.writeAsBytes(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
}

Future<void> _checkPreview(WidgetTester tester, File file, core.SpaceKind kind, bool list) async {
  final sheet = find.byKey(ValueKey('desk-sheet-${file.path}'));
  final raw = find.descendant(of: sheet, matching: find.byType(RawImage));
  await pumpUntil(tester, () => raw.evaluate().isNotEmpty && tester.widget<RawImage>(raw).image != null);
  final boundary = tester.element(sheet).findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
  final box = tester.renderObject<RenderBox>(raw);
  final rect = box.localToGlobal(Offset.zero, ancestor: boundary) & box.size;
  if (list) {
    expect(rect.size, const Size(85, 55));
  } else {
    expect(rect.width / rect.height, closeTo(1.56, 0.02));
  }
  final infinite = kind == core.SpaceKind.infinite;
  final width = rect.height * (infinite ? 1000 / 1292 : 210 / 297);
  final gutter = BrandTokens.of(tester.element(sheet)).sheetPlain.toARGB32();
  final ratio = tester.view.devicePixelRatio;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: ratio);
    try {
      final pixels = (await image.toByteData())!;
      void sample(double dx, double y, int color) {
        final xPx = ((rect.center.dx + dx) * ratio).floor();
        final yPx = ((rect.top + y * rect.height) * ratio).floor();
        final i = (yPx * image.width + xPx) * 4;
        for (var channel = 0; channel < 3; channel++) {
          final expected = (color >> (16 - 8 * channel)) & 255;
          expect(pixels.getUint8(i + channel), closeTo(expected, 12),
              reason: '$kind list=$list dx=$dx y=$y channel=$channel');
        }
      }

      for (final side in [-1, 1]) {
        sample(side * rect.width * 0.4, 0.5, infinite ? _paper : gutter);
        sample(side * width * 0.43, 0.5, _paper);
        if (!infinite) sample(side * width * 0.57, 0.5, gutter);
        for (final y in [0.1, 0.9]) {
          sample(side * width * 0.15, y, _ink);
          sample(side * width * 0.38, y, _paper);
        }
      }
      if (infinite) {
        sample(-width * 0.22, 0.46, 0xFF6D4C41);
        sample(width * 0.22, 0.54, 0xFF00ACC1);
        sample(0, 0.38, _paper);
        sample(0, 0.62, _paper);
      }
    } finally {
      image.dispose();
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('Desk grid and list preserve edge ink and image proportions and extend only infinite paper', (tester) async {
    final root = Directory.systemTemp.createTempSync('canvelis-preview-geometry-');
    addTearDown(() => root.delete(recursive: true));
    addTearDown(tester.view.reset);
    addTearDown(() => core.setPenStyle(color: 0xFF202020, widthPx: 3));
    tester.view.devicePixelRatio = 1.5;
    tester.view.physicalSize = const Size(1230, 1770);
    final paths = LibraryPaths.context;
    final folder = Directory(paths.join(root.path, 'Canvases'))..createSync();
    final files = {
      for (final kind in core.SpaceKind.values) kind: File(paths.join(folder.path, '${kind.name}.cnvl')),
    };
    await tester.runAsync(() async {
      for (final entry in files.entries) {
        await _saveCanvas(entry.value, entry.key);
      }
    });
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasesScreen(
        rootPath: folder.path,
        settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true),
        previewCache: PreviewCache(cacheDirectory: paths.join(root.path, 'cache')),
        onOpenCanvas: (path, {origin}) async {},
        onNewCanvas: (_) async {},
        onOpenFile: () async {},
        onSettingsChanged: (settings) async => settings,
        onPickFolder: () async => null,
        onRootMissing: () {},
      ),
    ));
    for (final list in [false, true]) {
      if (list) {
        await tester.tap(find.byTooltip('List view'));
        await tester.pump();
      }
      for (final entry in files.entries) {
        await _checkPreview(tester, entry.value, entry.key, list);
      }
    }
  });
}
