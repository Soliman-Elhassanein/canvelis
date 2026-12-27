import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/vello_pixel_compare.dart';

ByteData _makeRgba(int w, int h, int bg, List<(ui.Rect, int)> rects) {
  final data = ByteData(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var color = bg;
      for (final (r, c) in rects) {
        if (x >= r.left && x < r.right && y >= r.top && y < r.bottom) {
          color = c;
        }
      }
      data.setUint32((y * w + x) * 4, color);
    }
  }
  return data;
}

void main() {
  const white = 0xffffffff;
  const ink = 0x202020ff;
  const chrome = 0x0080ffff;
  const originRect = ui.Rect.fromLTWH(10, 10, 20, 20);
  const destRect = ui.Rect.fromLTWH(50, 50, 20, 20);
  const roi = ui.Rect.fromLTWH(0, 0, 100, 100);

  test('comparePixelBuffers passes on exact match and rejects missing, stale, and doubled tiles', () {
    final reference = _makeRgba(100, 100, white, [(destRect, ink)]);
    final exact = _makeRgba(100, 100, white, [(destRect, ink)]);
    final missing = _makeRgba(100, 100, white, const []);
    final stale = _makeRgba(100, 100, white, [(originRect, ink)]);
    final doubled = _makeRgba(100, 100, white, [(originRect, ink), (destRect, ink)]);

    final exactCmp = comparePixelBuffers(exact, reference, width: 100, height: 100, pixelRatio: 1, roi: roi);
    expect(exactCmp.ink, 400);
    expect(exactCmp.far, 0);
    expect(exactCmp.stray, 0);

    final missingCmp = comparePixelBuffers(missing, reference, width: 100, height: 100, pixelRatio: 1, roi: roi);
    expect(missingCmp.shownInk, 0);
    expect(missingCmp.farFraction, 1.0);

    final staleCmp = comparePixelBuffers(stale, reference, width: 100, height: 100, pixelRatio: 1, roi: roi);
    expect(staleCmp.farFraction, 1.0);
    expect(staleCmp.strayFraction, 1.0);

    final doubledCmp = comparePixelBuffers(doubled, reference, width: 100, height: 100, pixelRatio: 1, roi: roi);
    expect(doubledCmp.far, 0);
    expect(doubledCmp.strayFraction, 1.0);
  });

  test('comparePixelBuffers masks only explicit chrome rectangles', () {
    const chromeRect = ui.Rect.fromLTWH(80, 80, 15, 15);
    final reference = _makeRgba(100, 100, white, [(destRect, ink)]);
    final withChrome = _makeRgba(100, 100, white, [(destRect, ink), (chromeRect, chrome)]);

    final unmasked = comparePixelBuffers(withChrome, reference, width: 100, height: 100, pixelRatio: 1, roi: roi);
    expect(unmasked.stray, 225);

    final masked = comparePixelBuffers(
      withChrome,
      reference,
      width: 100,
      height: 100,
      pixelRatio: 1,
      roi: roi,
      maskedRects: const [chromeRect],
    );
    expect(masked.maskedPixels, 225);
    expect(masked.far, 0);
    expect(masked.stray, 0);
  });
}
