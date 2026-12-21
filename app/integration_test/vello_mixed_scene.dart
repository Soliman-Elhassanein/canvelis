import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/src/rust/api.dart' as core;

class MixedSceneStats {
  const MixedSceneStats({
    required this.seed,
    required this.totalStrokes,
    required this.totalPoints,
    required this.scales,
    required this.perScaleStrokes,
    required this.perScalePoints,
  });

  final int seed;
  final int totalStrokes;
  final int totalPoints;
  final List<int> scales;
  final Map<String, int> perScaleStrokes;
  final Map<String, int> perScalePoints;

  Map<String, Object?> toJson() => {
        'seed': seed,
        'total_strokes': totalStrokes,
        'total_points': totalPoints,
        'scales': scales,
        'per_scale_strokes': perScaleStrokes,
        'per_scale_points': perScalePoints,
      };
}

MixedSceneStats buildSyntheticMixedScene({
  required int seed,
  required ui.Size viewport,
}) {
  final rng = math.Random(seed);
  var seq = seed * 10000;
  var tUs = seed * 1000000;
  final perScaleStrokes = <String, int>{};
  final perScalePoints = <String, int>{};
  var totalStrokes = 0;
  var totalPoints = 0;

  void syncFrame() {
    core.frame(
      width: viewport.width,
      height: viewport.height,
      frameIntervalUs: BigInt.from(8333),
    );
  }

  void drawCurve(List<(double, double, double)> pts, String scaleKey) {
    if (pts.length < 2) return;
    final id = BigInt.from(++seq);
    core.pointerDown(
      id: id,
      x: pts.first.$1,
      y: pts.first.$2,
      pressure: pts.first.$3,
      tUs: BigInt.from(tUs += 50000),
    );
    for (final p in pts.skip(1)) {
      core.pointerMove(
        id: id,
        x: p.$1,
        y: p.$2,
        pressure: p.$3,
        tUs: BigInt.from(tUs += 4000),
      );
    }
    core.pointerUp(id: id, tUs: BigInt.from(tUs += 4000));
    totalStrokes++;
    totalPoints += pts.length;
    perScaleStrokes[scaleKey] = (perScaleStrokes[scaleKey] ?? 0) + 1;
    perScalePoints[scaleKey] = (perScalePoints[scaleKey] ?? 0) + pts.length;
  }

  core.loadScene(seed: BigInt.zero, strokes: 0);
  syncFrame();

  final cx = viewport.width * 0.5;
  final cy = viewport.height * 0.5;
  final penColors = const [0xFF202020, 0xFF1565C0, 0xFFC62828, 0xFF2E7D32];
  final hlColors = const [0xFFFFEB3B, 0xFF38BDF8, 0xFFF472B6];

  core.setZoomLog10(targetLog10: -2.0, keepHistory: false);
  syncFrame();
  core.setTool(tool: core.Tool.highlight);
  for (var i = 0; i < 6; i++) {
    core.setHighlighterStyle(color: hlColors[i % hlColors.length], widthPx: 18.0);
    final y = cy - 180 + i * 70 + rng.nextDouble() * 14;
    drawCurve(
      List.generate(30, (k) {
        final u = k / 29.0;
        return (cx - 260 + u * 520, y + 18 * math.sin(u * math.pi * 2 + i), 0.5);
      }),
      '-2',
    );
  }
  core.setTool(tool: core.Tool.draw);
  for (var i = 0; i < 18; i++) {
    core.setPenStyle(color: penColors[i % penColors.length], widthPx: 2.5 + (i % 3));
    final ox = cx - 220 + (i % 6) * 85 + rng.nextDouble() * 15;
    final oy = cy - 150 + (i ~/ 6) * 120 + rng.nextDouble() * 15;
    drawCurve(
      List.generate(40, (k) {
        final u = k / 39.0;
        final x = ox + u * 95 + 8 * math.sin(u * 10 + i);
        final y = oy + 22 * math.sin(u * 6 + i * 0.7) + 6 * math.cos(u * 14);
        final p = 0.25 + 0.65 * (0.5 + 0.5 * math.sin(u * math.pi * 3 + i));
        return (x, y, p);
      }),
      '-2',
    );
  }
  syncFrame();

  core.setZoomLog10(targetLog10: 0.0, keepHistory: false);
  syncFrame();
  core.setTool(tool: core.Tool.highlight);
  for (var i = 0; i < 14; i++) {
    core.setHighlighterStyle(color: hlColors[i % hlColors.length], widthPx: 16.0);
    final horiz = i < 8;
    drawCurve(
      List.generate(26, (k) {
        final u = k / 25.0;
        if (horiz) {
          final y = cy - 140 + i * 38 + rng.nextDouble() * 8;
          return (cx - 220 + u * 440, y + 8 * math.sin(u * 6 + i), 0.5);
        }
        final x = cx - 160 + (i - 8) * 64 + rng.nextDouble() * 8;
        return (x + 8 * math.sin(u * 6 + i), cy - 160 + u * 320, 0.5);
      }),
      '0',
    );
  }
  core.setTool(tool: core.Tool.draw);
  for (var i = 0; i < 100; i++) {
    core.setPenStyle(color: penColors[i % penColors.length], widthPx: 1.8 + (i % 4) * 0.7);
    final row = i ~/ 10;
    final col = i % 10;
    final ox = cx - 190 + col * 38 + (rng.nextDouble() - 0.5) * 8;
    final oy = cy - 140 + row * 28 + (rng.nextDouble() - 0.5) * 6;
    drawCurve(
      List.generate(30, (k) {
        final u = k / 29.0;
        final x = ox + u * 32 + 4 * math.sin(u * 12 + i);
        final y = oy + 9 * math.sin(u * 8 + i * 0.5) * math.cos(u * 3);
        final p = 0.2 + 0.75 * (0.5 + 0.5 * math.sin(u * math.pi * 2 + col));
        return (x, y, p);
      }),
      '0',
    );
  }
  for (var i = 0; i < 16; i++) {
    core.setPenStyle(color: penColors[i % penColors.length], widthPx: 2.2);
    final a = i * math.pi / 8;
    drawCurve(
      List.generate(55, (k) {
        final u = k / 54.0;
        final r = 40 + u * 210;
        final x = cx + math.cos(a + u * 0.6) * r;
        final y = cy + math.sin(a + u * 0.6) * r * 0.7;
        final p = 0.3 + 0.6 * math.sin(u * math.pi);
        return (x, y, p);
      }),
      '0',
    );
  }
  for (var i = 0; i < 18; i++) {
    core.setPenStyle(color: penColors[i % penColors.length], widthPx: 2.0);
    final side = i % 2 == 0 ? -1.0 : 1.0;
    final ox = cx + side * (250 + (i % 3) * 35);
    final oy = cy - 180 + (i ~/ 2) * 40;
    drawCurve(
      List.generate(24, (k) {
        final u = k / 23.0;
        return (ox + u * 45, oy + 12 * math.sin(u * 9 + i), 0.4 + 0.4 * u);
      }),
      '0',
    );
  }
  syncFrame();

  core.setZoomLog10(targetLog10: 3.0, keepHistory: false);
  syncFrame();
  core.setTool(tool: core.Tool.highlight);
  for (var i = 0; i < 6; i++) {
    core.setHighlighterStyle(color: hlColors[i % hlColors.length], widthPx: 14.0);
    final y = cy - 100 + i * 40;
    drawCurve(
      List.generate(24, (k) => (cx - 160 + (k / 23.0) * 320, y + 6 * math.sin(k * 0.4), 0.5)),
      '3',
    );
  }
  core.setTool(tool: core.Tool.draw);
  for (var i = 0; i < 48; i++) {
    core.setPenStyle(color: penColors[i % penColors.length], widthPx: 1.8 + (i % 3) * 0.6);
    final row = i ~/ 8;
    final col = i % 8;
    final ox = cx - 160 + col * 42;
    final oy = cy - 105 + row * 36;
    drawCurve(
      List.generate(28, (k) {
        final u = k / 27.0;
        final x = ox + u * 34 + 3 * math.cos(u * 10 + i);
        final y = oy + 10 * math.sin(u * 7 + row);
        final p = 0.25 + 0.65 * (0.5 + 0.5 * math.sin(u * math.pi * 2 + i));
        return (x, y, p);
      }),
      '3',
    );
  }
  syncFrame();

  core.setZoomLog10(targetLog10: 0.0, keepHistory: false);
  syncFrame();
  core.invalidateTiles();

  return MixedSceneStats(
    seed: seed,
    totalStrokes: totalStrokes,
    totalPoints: totalPoints,
    scales: const [-2, 0, 3],
    perScaleStrokes: perScaleStrokes,
    perScalePoints: perScalePoints,
  );
}
