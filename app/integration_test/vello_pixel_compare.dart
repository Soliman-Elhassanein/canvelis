import 'dart:typed_data';
import 'dart:ui' as ui;

class PixelComparison {
  const PixelComparison({
    required this.ink,
    required this.shownInk,
    required this.far,
    required this.stray,
    required this.maskedPixels,
  });

  final int ink;
  final int shownInk;
  final int far;
  final int stray;
  final int maskedPixels;

  double get farFraction => ink == 0 ? (far == 0 ? 0.0 : 1.0) : far / ink;
  double get strayFraction => ink == 0 ? (stray == 0 ? 0.0 : 1.0) : stray / ink;

  Map<String, Object?> toJson() => {
        'ink': ink,
        'shown_ink': shownInk,
        'far': far,
        'stray': stray,
        'masked_pixels': maskedPixels,
        'far_fraction': double.parse(farFraction.toStringAsFixed(4)),
        'stray_fraction': double.parse(strayFraction.toStringAsFixed(4)),
      };
}

int _channelGap(int a, int b) {
  var most = 0;
  for (var shift = 8; shift < 32; shift += 8) {
    final d = (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs();
    if (d > most) most = d;
  }
  return most;
}

PixelComparison comparePixelBuffers(
  ByteData actual,
  ByteData reference, {
  required int width,
  required int height,
  required double pixelRatio,
  required ui.Rect roi,
  List<ui.Rect> maskedRects = const [],
  int channelTolerance = 64,
}) {
  final paper = reference.getUint32(0);
  final physMasks = [
    for (final r in maskedRects)
      ui.Rect.fromLTRB(
        r.left * pixelRatio,
        r.top * pixelRatio,
        r.right * pixelRatio,
        r.bottom * pixelRatio,
      ),
  ];

  bool isMasked(int x, int y) {
    for (final m in physMasks) {
      if (x >= m.left && x < m.right && y >= m.top && y < m.bottom) return true;
    }
    return false;
  }

  var ink = 0;
  var shownInk = 0;
  var far = 0;
  var stray = 0;
  var masked = 0;

  final y0 = (roi.top * pixelRatio).round().clamp(0, height - 1);
  final y1 = (roi.bottom * pixelRatio).round().clamp(0, height);
  final x0 = (roi.left * pixelRatio).round().clamp(0, width - 1);
  final x1 = (roi.right * pixelRatio).round().clamp(0, width);

  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      if (isMasked(x, y)) {
        masked++;
        continue;
      }
      final i = (y * width + x) * 4;
      final aPx = actual.getUint32(i);
      final rPx = reference.getUint32(i);
      if (_channelGap(aPx, paper) > channelTolerance) shownInk++;
      final gap = _channelGap(aPx, rPx);
      if (_channelGap(rPx, paper) > channelTolerance) {
        ink++;
        if (gap > channelTolerance) far++;
      } else if (gap > channelTolerance) {
        stray++;
      }
    }
  }

  return PixelComparison(
    ink: ink,
    shownInk: shownInk,
    far: far,
    stray: stray,
    maskedPixels: masked,
  );
}
