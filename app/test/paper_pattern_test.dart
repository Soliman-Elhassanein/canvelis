import 'package:canvelis/screens/paper_cover_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() => RustLib.init());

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
  });
}
