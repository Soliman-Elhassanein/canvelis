import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/paper_painter.dart';
import 'package:canvelis/screens/paper_cover_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('at 1x all infinite dots and rules match the same paper on a page', () async {
    const size = ui.Size(128, 128);
    for (final kind in [core.PaperPattern.dotted, core.PaperPattern.grid, core.PaperPattern.lined]) {
      core.newConfiguredCanvas(config: CanvasSetupDefaults(
        spaceKind: core.SpaceKind.infinite,
        paperPattern: core.PaperPattern.customPattern,
        customBasePattern: kind,
        customSpacingMm: 3,
        customLineColor: 0xA0415570,
      ).toNewCanvasConfig());
      final pattern = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(16667)).infinitePattern!;
      final paper = core.canvasSpaceInfo().defaultPaper;
      final step = pattern.fineSpacingPx;
      expect(step, closeTo(3 * 96 / 25.4, 0.001));
      Future<int> coverage(bool infinite) async {
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        if (infinite) {
          paintInfinitePaper(canvas, size, paper, pattern);
        } else {
          final rect = ui.Rect.fromLTWH(pattern.phaseXPx - 8 * step, pattern.phaseYPx - 8 * step, 24 * step, 24 * step);
          paintPagePaper(canvas, rect, paper, pageWidthMm: 72, pageHeightMm: 72);
        }
        final picture = recorder.endRecording();
        final image = await picture.toImage(128, 128);
        final data = await image.toByteData();
        image.dispose();
        picture.dispose();
        var total = 0;
        for (var i = 0; i < data!.lengthInBytes; i += 4) {
          total += 255 - data.getUint8(i);
        }
        return total;
      }
      final page = await coverage(false);
      expect(page, greaterThan(0));
      expect(await coverage(true), closeTo(page, page * 0.02), reason: kind.name);
    }
  });

  test('reducing infinite dot spacing increases density without changing zoom', () {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(
      spaceKind: core.SpaceKind.infinite,
      paperPattern: core.PaperPattern.customPattern,
      customBasePattern: core.PaperPattern.dotted,
      customSpacingMm: 16,
    ).toNewCanvasConfig());
    final before = core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16667)).infinitePattern!;
    final paper = core.canvasSpaceInfo().defaultPaper;
    expect(core.setPaper(spec: copyPaper(paper, spacingMm: 4), allPages: true), isNull);
    final after = core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16667)).infinitePattern!;
    expect(after.fineSpacingPx, closeTo(before.fineSpacingPx / 4, 0.001));
    expect(after.coarseSpacingPx, closeTo(before.coarseSpacingPx / 4, 0.001));
    expect(after.fineAlpha, before.fineAlpha);
  });

  test('leaving image paper drops the image, so the core accepts the new paper', () {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    const base = PaperPalette.defaultPaperSpec;
    final image = core.PaperSpecOut(
      pattern: core.PaperPattern.customImage,
      paperColor: base.paperColor,
      basePattern: base.basePattern,
      spacingMm: base.spacingMm,
      marginEnabled: base.marginEnabled,
      marginMm: base.marginMm,
      lineColor: base.lineColor,
      imageAssetId: 7,
      imageCoverFit: base.imageCoverFit,
    );
    final lined = paperWithPattern(image, core.PaperPattern.lined);
    expect(lined.imageAssetId, isNull);
    expect(core.setPaper(spec: lined, allPages: true), isNull);
    expect(paperWithPattern(image, core.PaperPattern.customImage).imageAssetId, 7);
    expect(copyPaper(image, imageAssetId: 9).imageAssetId, 9);
    expect(copyPaper(image, pattern: core.PaperPattern.blank, imageAssetId: 9).imageAssetId, isNull);
    expect(paperPatternLabel(core.PaperPattern.customImage), 'Image');
    expect(const CanvasSetupDefaults(paperPattern: core.PaperPattern.customImage).shortSummary(), endsWith('· Blank'));
  });
}
