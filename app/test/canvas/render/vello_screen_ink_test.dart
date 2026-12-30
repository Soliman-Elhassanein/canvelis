import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

class _RasterCalls extends BaseHandler {
  int count = 0;

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    if (task.constMeta.debugName == 'vello_screen_runs') count++;
    return super.executeSync(task);
  }
}

class _CountingCanvas implements ui.Canvas {
  _CountingCanvas(this._inner);

  final ui.Canvas _inner;
  int paths = 0;
  int vertices = 0;

  @override
  void save() => _inner.save();

  @override
  void restore() => _inner.restore();

  @override
  void translate(double dx, double dy) => _inner.translate(dx, dy);

  @override
  void scale(double sx, [double? sy]) => _inner.scale(sx, sy);

  @override
  void transform(Float64List matrix4) => _inner.transform(matrix4);

  @override
  void drawPath(ui.Path path, ui.Paint paint) {
    paths++;
    _inner.drawPath(path, paint);
  }

  @override
  void drawVertices(ui.Vertices vertices, ui.BlendMode blendMode, ui.Paint paint) {
    this.vertices++;
    _inner.drawVertices(vertices, blendMode, paint);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Spec {
  _Spec(this.color, this.contours, {this.highlighter = false});

  final int color;
  final List<List<double>> contours;
  final bool highlighter;
}

class _Builder {
  final _points = <double>[];
  final _counts = <int>[];
  final runs = <StyleRun>[];

  void addSpec(_Spec spec) {
    final start = _counts.length;
    final pointStart = _points.length;
    for (final contour in spec.contours) {
      _points.addAll(contour);
      _counts.add(contour.length ~/ 2);
    }
    runs.add(
      StyleRun(
        color: spec.color,
        isHighlighter: spec.highlighter,
        indexStart: 0,
        indexCount: 0,
        outlineStart: start,
        outlineCount: spec.contours.length,
        outlinePointStart: pointStart,
        bounds: Float32List(0),
      ),
    );
  }

  void addRect(int color, double l, double t, double r, double b, {bool highlighter = false}) {
    addSpec(_Spec(color, [_rect(l, t, r, b)], highlighter: highlighter));
  }

  Mesh get mesh => Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List.fromList(_points),
        outlineCounts: Uint32List.fromList(_counts),
      );

  VelloInk build({HighlighterOverlap overlap = HighlighterOverlap.blend, bool darkPaper = false}) =>
      VelloInk.of(mesh, runs, overlap: overlap, darkPaper: darkPaper, frame: true)!;
}

List<double> _rect(double l, double t, double r, double b) => [l, t, r, t, r, b, l, b];

List<double> _quad(double x0, double y0, double x1, double y1, double width) {
  final dx = x1 - x0;
  final dy = y1 - y0;
  final len = math.sqrt(dx * dx + dy * dy);
  final nx = -dy / len * width / 2;
  final ny = dx / len * width / 2;
  return [x0 + nx, y0 + ny, x1 + nx, y1 + ny, x1 - nx, y1 - ny, x0 - nx, y0 - ny];
}

const InkPlacement _identity = (a: 1, b: 0, c: 0, d: 1, x: 0, y: 0);
const _paper = ui.Color(0xffffffff);
const _darkPaper = ui.Color(0xff1e1e24);
const _yellow = 0xfff5c518;
const _pink = 0xffec407a;
const _cyan = 0xff38bdf8;
const _dark = 0xff202020;
const _blue = 0xff1565c0;
const _green = 0x8000a040;
const _orange = 0x80cc4400;

final _calls = _RasterCalls();

VelloInk _inkFrom(
  List<_Spec> specs, {
  HighlighterOverlap overlap = HighlighterOverlap.blend,
  bool darkPaper = false,
}) {
  final builder = _Builder();
  for (final spec in specs) {
    builder.addSpec(spec);
  }
  return builder.build(overlap: overlap, darkPaper: darkPaper);
}

Future<({Uint8List bytes, int rasters, int paths, int vertices, int visited, int flushes})> _render(
  ui.Size size,
  double ratio,
  void Function(ScreenInk ink, _CountingCanvas canvas) draw, {
  ui.Color background = _paper,
  ui.Rect? region,
}) async {
  final recorder = ui.PictureRecorder();
  final raw = ui.Canvas(recorder);
  raw.drawRect(ui.Offset.zero & size, ui.Paint()..color = background);
  final canvas = _CountingCanvas(raw);
  final screen = ScreenInk(size, ratio, maxPixels: 1 << 22, maxRuns: 1 << 22, region: region);
  _calls.count = 0;
  draw(screen, canvas);
  screen.flush(canvas);
  final rasters = _calls.count;
  final visited = screen.debugVisitedContours;
  final flushes = screen.debugFlushes;
  final picture = recorder.endRecording();
  final width = math.max(1, (size.width * ratio).ceil());
  final height = math.max(1, (size.height * ratio).ceil());
  final image = await picture.toImage(width, height);
  picture.dispose();
  final data = (await image.toByteData())!;
  image.dispose();
  return (
    bytes: data.buffer.asUint8List(),
    rasters: rasters,
    paths: canvas.paths,
    vertices: canvas.vertices,
    visited: visited,
    flushes: flushes,
  );
}

String _diffSummary(Uint8List actual, Uint8List expected, int width) {
  if (actual.length != expected.length) {
    return 'length ${actual.length} != ${expected.length}';
  }
  var pixels = 0;
  var maxDelta = 0;
  for (var i = 0; i < actual.length; i += 4) {
    var pixelMax = 0;
    for (var c = 0; c < 4; c++) {
      final delta = (actual[i + c] - expected[i + c]).abs();
      if (delta > pixelMax) pixelMax = delta;
    }
    if (pixelMax > 0) {
      pixels++;
      if (pixelMax > maxDelta) maxDelta = pixelMax;
    }
  }
  final total = actual.length ~/ 4;
  return '$pixels/$total pixels differ (width=$width), maxDelta=$maxDelta';
}

void _expectExactBytes(Uint8List actual, Uint8List expected, int width, {String? reason}) {
  expect(
    actual,
    expected,
    reason: reason == null
        ? _diffSummary(actual, expected, width)
        : '$reason: ${_diffSummary(actual, expected, width)}',
  );
}

Future<({Uint8List bytes, int rasters, int paths, int vertices, int visited, int flushes})> _renderBaselineFlushPerLayer(
  ui.Size size,
  double ratio,
  List<_Spec> specs,
  InkPlacement placement, {
  HighlighterOverlap overlap = HighlighterOverlap.blend,
  bool darkPaper = false,
  bool useMarks = false,
  ui.Color background = _paper,
  ui.Rect? region,
}) =>
    _render(
      size,
      ratio,
      (screen, canvas) {
        for (final spec in specs) {
          final single = _inkFrom([spec], overlap: overlap, darkPaper: darkPaper);
          if (spec.highlighter && !darkPaper) {
            screen.flush(canvas);
            if (useMarks) {
              screen.add(canvas, single, placement, marks: single.highlighterPaths());
            } else {
              screen.add(canvas, single, placement);
            }
          } else {
            screen.add(canvas, single, placement);
          }
        }
      },
      background: background,
      region: region,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init(handler: _calls));

  const size = ui.Size(64, 64);

  for (final overlap in HighlighterOverlap.values) {
    test('white highlighter lightens dark and blue ink with ${overlap.name} overlap', () async {
      final alpha = overlap == HighlighterOverlap.blend ? 96 : 112;
      for (final dark in [false, true]) {
        final ink = _inkFrom([
          _Spec(_dark, [_rect(0, 0, 32, 64)]),
          _Spec(_blue, [_rect(32, 0, 64, 64)]),
          _Spec(0xffffffff, [_rect(0, 8, 64, 36)], highlighter: true),
          _Spec(0x80ffffff, [_rect(0, 24, 64, 52)], highlighter: true),
        ], overlap: overlap, darkPaper: dark);
        final result = await _render(size, 1, (screen, canvas) {
          screen.add(canvas, ink, _identity);
        }, background: dark ? _darkPaper : _paper);
        int red(int x, int y) => result.bytes[(y * 64 + x) * 4];
        for (final (x, base) in [(16, 32), (48, 21)]) {
          final once = base + (255 - base) * alpha / 255;
          expect(red(x, 4), base);
          expect(red(x, 16), closeTo(once, 1));
          expect(red(x, 44), closeTo(base + (255 - base) * alpha / 510, 1));
          expect(red(x, 30), closeTo(once + (255 - once) * alpha / 510, 2));
        }
      }
    });
  }

  group('flush boundaries and exact bytes', () {
    test('disjoint srcOver layers separated by invisible darken layers retain both flushes and exact bytes', () async {
      final specs = [
        _Spec(_dark, [_rect(4, 4, 20, 18)]),
        _Spec(_yellow, [_rect(200, 10, 230, 30)], highlighter: true),
        _Spec(_pink, [_rect(-180, 12, -150, 28)], highlighter: true),
        _Spec(_blue, [_rect(38, 36, 58, 56)]),
      ];
      final ink = _inkFrom(specs);
      for (final (ratio, placement) in [
        (1.0, _identity),
        (1.5, (a: 1.15, b: 0.0, c: 0.0, d: 0.9, x: -1.35, y: 2.25)),
      ]) {
        final expected = await _renderBaselineFlushPerLayer(size, ratio, specs, placement);
        final actual = await _render(size, ratio, (screen, canvas) {
          screen.add(canvas, ink, placement);
        });
        _expectExactBytes(actual.bytes, expected.bytes, (size.width * ratio).ceil(), reason: 'ratio=$ratio');
        expect(expected.rasters, 2);
        expect(actual.rasters, expected.rasters, reason: 'ratio=$ratio');
      }
    });

    test('overlapping opaque crossing strokes match baseline two-flush bytes', () async {
      final specs = [
        _Spec(_dark, [_quad(4, 8, 56, 52, 4.5)]),
        _Spec(_yellow, [_rect(220, 220, 260, 250)], highlighter: true),
        _Spec(_blue, [_quad(56, 10, 6, 54, 4.5)]),
      ];
      final ink = _inkFrom(specs);
      final expected = await _renderBaselineFlushPerLayer(size, 1.5, specs, _identity);
      final actual = await _render(size, 1.5, (screen, canvas) {
        screen.add(canvas, ink, _identity);
      });
      _expectExactBytes(actual.bytes, expected.bytes, 96, reason: 'overlapping opaque across invisible darken');
      expect(actual.rasters, 2);
    });

    test('overlapping translucent strokes match baseline two-flush bytes', () async {
      final specs = [
        _Spec(_green, [_quad(6, 10, 56, 48, 14)]),
        _Spec(_yellow, [_rect(-240, -100, -190, -60)], highlighter: true),
        _Spec(0x801565c0, [_quad(52, 12, 8, 52, 14)]),
      ];
      final ink = _inkFrom(specs);
      final expected = await _renderBaselineFlushPerLayer(size, 1.5, specs, _identity);
      final actual = await _render(size, 1.5, (screen, canvas) {
        screen.add(canvas, ink, _identity);
      });
      _expectExactBytes(actual.bytes, expected.bytes, 96, reason: 'overlapping translucent across invisible darken');
      expect(actual.rasters, 2);
    });

    test('multiple invisible darken layers before a visible darken layer keep exact bytes', () async {
      final specs = [
        _Spec(_dark, [_rect(4, 8, 30, 20)]),
        _Spec(_yellow, [_rect(200, 0, 220, 20)], highlighter: true),
        _Spec(_pink, [_rect(0, 200, 20, 220)], highlighter: true),
        _Spec(_cyan, [_rect(14, 12, 48, 36)], highlighter: true),
        _Spec(_blue, [_rect(32, 24, 58, 54)]),
      ];
      final ink = _inkFrom(specs);
      final expected = await _renderBaselineFlushPerLayer(size, 1.0, specs, _identity);
      final actual = await _render(size, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity);
      });
      _expectExactBytes(actual.bytes, expected.bytes, 64);
      expect(actual.rasters, 3);
    });
  });

  group('occluded marks and mark-index preservation', () {
    for (final overlap in HighlighterOverlap.values) {
      test('skips offscreen marks and keeps visible mark aligned (${overlap.name})', () async {
        final specs = [
          _Spec(_dark, [_rect(4, 4, 24, 16)]),
          _Spec(_green, [_rect(6, 20, 32, 34)]),
          _Spec(_yellow, [_rect(200, 10, 240, 40)], highlighter: true),
          _Spec(_orange, [_rect(-240, 10, -200, 40)]),
          _Spec(_pink, [_rect(10, 200, 40, 240)], highlighter: true),
          _Spec(_cyan, [_rect(18, 12, 54, 46)], highlighter: true),
          _Spec(_blue, [_rect(28, 22, 56, 56)]),
        ];
        final visibleSpecs = [specs[0], specs[1], specs[5], specs[6]];
        final ink = _inkFrom(specs, overlap: overlap);
        final marks = ink.highlighterPaths();
        expect(marks, hasLength(5));
        final expected = await _renderBaselineFlushPerLayer(
          size,
          1.0,
          visibleSpecs,
          _identity,
          overlap: overlap,
          useMarks: true,
        );
        final actual = await _render(size, 1.0, (screen, canvas) {
          screen.add(canvas, ink, _identity, marks: marks);
        });
        _expectExactBytes(actual.bytes, expected.bytes, 64, reason: overlap.name);
        expect(actual.paths, 1, reason: 'only the visible highlighter mark should be drawn');
        expect(expected.paths, 1);
      });
    }
  });

  group('mixed transforms', () {
    test('handles translation, fractional scale, rotation with shear, custom region and multiple add calls', () async {
      final firstSpecs = [
        _Spec(_dark, [_rect(-40, 4, -10, 20)]),
        _Spec(_yellow, [_rect(0, 0, 16, 16)], highlighter: true),
        _Spec(_pink, [_rect(20, 0, 36, 16)], highlighter: true),
        _Spec(_cyan, [_rect(-40, -10, -20, 10)], highlighter: true),
      ];
      final secondSpecs = [
        _Spec(_green, [_rect(2, 2, 18, 14)]),
        _Spec(_pink, [_rect(100, 100, 120, 120)], highlighter: true),
        _Spec(_yellow, [
          for (var i = 0; i < 6; i++) _rect(i * 4.0, 20, i * 4.0 + 3, 28),
        ], highlighter: true),
      ];
      final firstInk = _inkFrom(firstSpecs);
      final secondInk = _inkFrom(secondSpecs);
      const InkPlacement rotatedShear = (a: 1.1, b: 0.45, c: -0.35, d: 1.25, x: 52.3, y: 18.7);
      const InkPlacement fractional = (a: 1.35, b: 0.0, c: 0.0, d: 1.35, x: 4.5, y: 6.25);
      const region = ui.Rect.fromLTRB(6, 6, 84, 84);

      for (final useMarks in [false, true]) {
        final expected = await _render(
          size,
          1.5,
          (screen, canvas) {
            for (final (specs, placement) in [
              (firstSpecs, rotatedShear),
              (secondSpecs, fractional),
            ]) {
              for (final spec in specs) {
                final single = _inkFrom([spec]);
                if (spec.highlighter) {
                  screen.flush(canvas);
                  screen.add(canvas, single, placement, marks: useMarks ? single.highlighterPaths() : null);
                } else {
                  screen.add(canvas, single, placement);
                }
              }
            }
          },
          region: region,
        );
        final actual = await _render(
          size,
          1.5,
          (screen, canvas) {
            screen.add(
              canvas,
              firstInk,
              rotatedShear,
              marks: useMarks ? firstInk.highlighterPaths() : null,
            );
            screen.add(
              canvas,
              secondInk,
              fractional,
              marks: useMarks ? secondInk.highlighterPaths() : null,
            );
          },
          region: region,
        );
        _expectExactBytes(actual.bytes, expected.bytes, 96, reason: 'useMarks=$useMarks');
        if (useMarks) {
          expect(actual.paths, 3, reason: 'only the three visible highlighter marks should be drawn');
        }
      }
    });
  });

  group('reflected transforms', () {
    final placements = <String, InkPlacement>{
      'horizontal': (a: -1.25, b: 0.0, c: 0.0, d: 1.25, x: 64.5, y: 4.25),
      'vertical': (a: 1.25, b: 0.0, c: 0.0, d: -1.25, x: 4.25, y: 64.5),
      'rotated-reflected': (a: -0.9, b: 0.65, c: 0.55, d: 1.05, x: 52.0, y: 12.0),
    };

    for (final entry in placements.entries) {
      for (final useMarks in [false, true]) {
        test('${entry.key} reflection matches baseline (useMarks=$useMarks)', () async {
          final specs = [
            _Spec(_dark, [_rect(10, 10, 26, 22)]),
            _Spec(_yellow, [_rect(-180, 10, -140, 30)], highlighter: true),
            _Spec(_pink, [_rect(16, 12, 34, 32)], highlighter: true),
            _Spec(_cyan, [_rect(10, -180, 30, -140)], highlighter: true),
            _Spec(_blue, [_rect(20, 24, 36, 36)]),
          ];
          final ink = _inkFrom(specs);
          final expected = await _renderBaselineFlushPerLayer(
            size,
            1.0,
            specs,
            entry.value,
            useMarks: useMarks,
          );
          final actual = await _render(size, 1.0, (screen, canvas) {
            screen.add(
              canvas,
              ink,
              entry.value,
              marks: useMarks ? ink.highlighterPaths() : null,
            );
          });
          _expectExactBytes(actual.bytes, expected.bytes, 64, reason: '${entry.key} useMarks=$useMarks');
          if (useMarks) {
            expect(actual.paths, 1, reason: '${entry.key}: offscreen reflected marks must be skipped');
          }
        });
      }
    }
  });

  group('darken, multiply and dark paper', () {
    test('light and dark paper match baseline across overlap modes', () async {
      final specs = [
        _Spec(_dark, [_rect(6, 10, 48, 22)]),
        _Spec(_yellow, [_rect(220, 220, 260, 240)], highlighter: true),
        _Spec(_pink, [_rect(12, 6, 36, 50)], highlighter: true),
        _Spec(_cyan, [_rect(-260, 10, -220, 30)], highlighter: true),
        _Spec(_blue, [_rect(20, 28, 56, 44)]),
      ];
      for (final overlap in HighlighterOverlap.values) {
        for (final darkPaper in [false, true]) {
          final background = darkPaper ? _darkPaper : _paper;
          final ink = _inkFrom(specs, overlap: overlap, darkPaper: darkPaper);
          final expected = await _renderBaselineFlushPerLayer(
            size,
            1.0,
            specs,
            _identity,
            overlap: overlap,
            darkPaper: darkPaper,
            background: background,
          );
          final actual = await _render(
            size,
            1.0,
            (screen, canvas) {
              screen.add(canvas, ink, _identity);
            },
            background: background,
          );
          _expectExactBytes(
            actual.bytes,
            expected.bytes,
            64,
            reason: 'overlap=${overlap.name} darkPaper=$darkPaper',
          );
        }
      }
    });
  });

  group('nearly visible contours', () {
    test('keeps barely overlapping and within-margin contours and rejects far ones', () async {
      final specs = [
        _Spec(_yellow, [_rect(-4, 10, 0.25, 20)], highlighter: true),
        _Spec(_pink, [_rect(63.75, 10, 68, 20)], highlighter: true),
        _Spec(_cyan, [_rect(-4, 24, -0.5, 34)], highlighter: true),
        _Spec(_yellow, [_rect(-4, 38, -1.5, 48)], highlighter: true),
        _Spec(_pink, [_rect(-10, 10, -3.5, 20)], highlighter: true),
        _Spec(_dark, [_rect(20, 20, 44, 44)]),
      ];
      final ink = _inkFrom(specs);
      final expected = await _renderBaselineFlushPerLayer(size, 1.0, specs, _identity);
      final actual = await _render(size, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity);
      });
      _expectExactBytes(actual.bytes, expected.bytes, 64);

      final actualMarks = await _render(size, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity, marks: ink.highlighterPaths());
      });
      expect(actualMarks.paths, 4, reason: 'only the contour past 2px outside is rejected');
    });

    test('rotated and reflected nearly visible contours match baseline bytes', () async {
      final specs = [
        _Spec(_yellow, [_rect(-1, 20, 10, 32)], highlighter: true),
        _Spec(_pink, [_rect(58, 20, 72, 32)], highlighter: true),
        _Spec(_cyan, [_rect(-24, 20, -12, 32)], highlighter: true),
      ];
      final ink = _inkFrom(specs);
      for (final placement in <InkPlacement>[
        (a: 0.9, b: 0.25, c: -0.25, d: 0.9, x: 2.0, y: 1.0),
        (a: -1.0, b: 0.15, c: 0.15, d: 1.0, x: 63.0, y: 1.0),
      ]) {
        final expected = await _renderBaselineFlushPerLayer(size, 1.0, specs, placement);
        final actual = await _render(size, 1.0, (screen, canvas) {
          screen.add(canvas, ink, placement);
        });
        _expectExactBytes(actual.bytes, expected.bytes, 64, reason: 'placement=$placement');
      }
    });
  });

  group('straddling multi-contour non-srcOver layer', () {
    test('rejects straddling invisible darken layer after flush and advances mark index', () async {
      final specs = [
        _Spec(_dark, [_rect(6, 6, 20, 20)]),
        _Spec(_yellow, [_rect(-60, 10, -40, 20), _rect(120, 10, 140, 20)], highlighter: true),
        _Spec(_cyan, [_rect(16, 16, 52, 44)], highlighter: true),
        _Spec(_blue, [_rect(30, 30, 56, 56)]),
      ];
      final ink = _inkFrom(specs);
      final expected = await _renderBaselineFlushPerLayer(size, 1.0, [specs[0], specs[2], specs[3]], _identity, useMarks: true);
      final actual = await _render(size, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity, marks: ink.highlighterPaths());
      });
      _expectExactBytes(actual.bytes, expected.bytes, 64);
      expect(actual.paths, 1, reason: 'straddling invisible darken layer must not draw its mark');
      expect(actual.visited, 5);

      final noMarks = await _render(size, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity);
      });
      final expectedNoMarks = await _renderBaselineFlushPerLayer(size, 1.0, specs, _identity);
      _expectExactBytes(noMarks.bytes, expectedNoMarks.bytes, 64);
      expect(noMarks.rasters, 3);
    });
  });

  group('empty viewport and non-finite safety', () {
    test('wholly offscreen ink and zero viewport emit zero rasters and zero paths', () async {
      final specs = [
        _Spec(_dark, [for (var i = 0; i < 8; i++) _rect(200 + i * 5.0, 200, 204 + i * 5.0, 220)]),
        _Spec(_yellow, [for (var i = 0; i < 6; i++) _rect(300 + i * 5.0, 200, 304 + i * 5.0, 220)], highlighter: true),
        _Spec(_pink, [_rect(-400, -400, -350, -350), _rect(-300, -300, -250, -250)], highlighter: true),
      ];
      final ink = _inkFrom(specs);
      final offscreen = await _render(size, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity, marks: ink.highlighterPaths());
      });
      expect(offscreen.rasters, 0);
      expect(offscreen.paths, 0);
      expect(offscreen.visited, 0);
      expect(offscreen.flushes, 0);
      final emptyPaper = await _render(size, 1.0, (_, _) {});
      _expectExactBytes(offscreen.bytes, emptyPaper.bytes, 64);

      final zero = await _render(ui.Size.zero, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity, marks: ink.highlighterPaths());
      });
      expect(zero.rasters, 0);
      expect(zero.paths, 0);
      expect(zero.visited, 0);
      expect(zero.flushes, 0);
    });

    test('edge-of-highlights view visits only visible layers contours', () async {
      final specs = [
        _Spec(_dark, [for (var i = 0; i < 20; i++) _rect(300 + i * 6.0, 20, 304 + i * 6.0, 40)]),
        for (var h = 0; h < 20; h++)
          _Spec(
            h.isEven ? _yellow : _pink,
            [_rect(320 + h * 10.0, 0, 326 + h * 10.0, 18), _rect(320 + h * 10.0, 24, 326 + h * 10.0, 42)],
            highlighter: true,
          ),
        _Spec(_cyan, [_rect(56, 8, 72, 24), _rect(58, 30, 74, 46)], highlighter: true),
        _Spec(_blue, [_rect(54, 12, 62, 20), _rect(54, 34, 62, 42)]),
      ];
      final ink = _inkFrom(specs);
      final expected = await _renderBaselineFlushPerLayer(size, 1.0, specs, _identity);
      final actual = await _render(size, 1.0, (screen, canvas) {
        screen.add(canvas, ink, _identity);
      });
      _expectExactBytes(actual.bytes, expected.bytes, 64);
      expect(ink.counts.length, 64);
      expect(actual.visited, 4);
      expect(actual.flushes, 2);
      expect(actual.rasters, 2);
    });

    test('a non-finite translation cannot hide a layer beyond the opposite axis', () {
      final ink = _inkFrom([
        _Spec(_dark, [_rect(0, 200, 20, 220), _rect(30, 200, 40, 220)]),
      ]);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      const InkPlacement placement = (a: 1, b: 0, c: 0, d: 1, x: double.nan, y: 0);
      expect(
        () => ScreenInk(size, 1).add(canvas, ink, placement),
        throwsA(isA<ScreenInkBudgetExceeded>()),
      );
      recorder.endRecording().dispose();
    });

    test('non-finite contours still throw ScreenInkBudgetExceeded', () {
      for (final bad in [double.nan, double.infinity]) {
        final ink = _inkFrom([
          _Spec(_dark, [
            [bad, 0, 10, 0, 10, 10, 0, 10],
          ]),
        ]);
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        final screen = ScreenInk(size, 1.0);
        expect(
          () {
            screen.add(canvas, ink, _identity);
            screen.flush(canvas);
          },
          throwsA(isA<ScreenInkBudgetExceeded>()),
          reason: 'bad=$bad',
        );
        recorder.endRecording().dispose();
      }
    });
  });
}
