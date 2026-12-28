import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart' show debugPrint, listEquals;
import 'package:flutter_test/flutter_test.dart';

const _left = 13, _top = 17;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  for (final (width, height) in [(1104, 128), (2184, 1120)]) {
    for (final dense in [false, true]) {
      final name = '${width}x$height ${dense ? 'dense' : 'sparse'}';
      test('$name keeps full-copy pixels and measures tile geometry', () {
        final points = _CountingPoints();
        final scene = _Scene(width, height, dense, points);
        final full = scene.capture(points, full: true);
        final culled = scene.capture(points, full: false);
        expect(listEquals(culled.pixels, full.pixels), isTrue);
        expect(full.bytes.values.every((n) => n == points.length * Float32List.bytesPerElement), isTrue);
        expect(culled.total, greaterThan(0));
        expect(culled.total, dense ? lessThanOrEqualTo(full.total) : lessThan(full.total));
        if (!dense) {
          final crossing = height > 1024 ? 3 : 5;
          expect(culled.bytes[(_left + 1024, _top)], crossing * 8 * Float32List.bytesPerElement);
        }

        final y = height > 1024 ? 1024 : 64;
        for (final row in [y - 1, y]) {
          for (final x in [1023, 1024]) {
            expect(culled.pixels[row * width + x], 0);
            expect(culled.pixels[(row - 12) * width + x], 0xffff0000);
            final blend = culled.pixels[(row + 12) * width + x];
            expect(blend >>> 24, 255);
            expect(blend & 255, greaterThan(100));
            expect((blend >> 16) & 255, greaterThan(100));
          }
        }
        expect(culled.pixels.last, 0xff00ff00);
        if (const bool.fromEnvironment('RASTER_TILE_BENCH')) {
          debugPrint('$name pointBytes full=${full.bytes} total=${full.total} '
              'culled=${culled.bytes} total=${culled.total}');
          _benchmark(name, _Scene(width, height, dense, InkPoints()));
        }
      });
    }
  }
}

class _CountingPoints extends InkPoints {
  int bytes = 0;

  @override
  double operator [](int i) {
    bytes += Float32List.bytesPerElement;
    return super[i];
  }
}

class _Capture {
  _Capture(int size) : pixels = Uint32List(size);

  final Uint32List pixels;
  final bytes = <(int, int), int>{};
  int get total => bytes.values.fold(0, (sum, n) => sum + n);
}

class _Scene {
  _Scene(this.width, this.height, bool dense, this.points) {
    void rect(double l, double t, double r, double b, {bool reverse = false}) {
      final box = ui.Rect.fromLTRB(l + _left, t + _top, r + _left, b + _top);
      bounds.add(box);
      counts.add(4);
      points.add(box.left, box.top);
      points.add(reverse ? box.left : box.right, reverse ? box.bottom : box.top);
      points.add(box.right, box.bottom);
      points.add(reverse ? box.right : box.left, reverse ? box.top : box.bottom);
    }

    final y = height > 1024 ? 1024.0 : 64.0;
    if (dense) {
      for (var row = 0.25; row < height; row += 8) {
        if ((row - y).abs() < 32) continue;
        for (var x = 0.5; x < width; x += 32) {
          rect(x, row, x + 28, row + 6);
        }
      }
    } else {
      for (var x = 0.5; x < 960; x += 12) {
        rect(x, 2, x + 8, 12);
      }
    }
    words.addAll([0, 0xff334455, counts.length]);
    rect(990.25, y - 24, 1058.5, y + 24);
    rect(8, 20, 16, 28);
    rect(1016, y - 6, 1032, y + 6, reverse: true);
    rect(1020, y - 20, 1028, y - 10);
    words.addAll([0, 0xffff0000, 4]);
    rect(1010, y + 8, 1038, y + 18);
    words.addAll([0, 0x800000ff, 1]);
    rect(width - 9.5, height - 8.5, width + 11.0, height + 4.0);
    words.addAll([0, 0xff00ff00, 1]);
    values = Float64List.fromList([
      for (var i = 0; i < words.length; i += 3) ...<double>[1, 0, 0, 1, 0, 0],
    ]);
  }

  final int width, height;
  final InkPoints points;
  final bounds = <ui.Rect>[];
  final counts = <int>[];
  final words = <int>[];
  late final Float64List values;

  _Capture capture(_CountingPoints source, {required bool full}) {
    final result = _Capture(width * height);
    source.bytes = 0;
    raster(full, (runs, x, y) {
      result.bytes[(x, y)] = source.bytes;
      source.bytes = 0;
      if (runs == null) fail('Raster rejected tile ($x, $y)');
      for (var i = 0; i < runs.length; i += 4) {
        final offset = (y - _top + runs[i + 2]) * width + x - _left;
        result.pixels.fillRange(offset + runs[i], offset + runs[i + 1], runs[i + 3]);
      }
    });
    return result;
  }

  void raster(bool full, void Function(Uint32List?, int, int) draw) {
    if (!full) {
      ScreenInk.rasterTiles(_left, _top, width, height, words, values, points, counts, bounds, draw);
      return;
    }
    final commands = Uint32List.fromList(words);
    final lengths = Uint32List.fromList(counts);
    for (var y = _top; y < _top + height; y += 1024) {
      for (var x = _left; x < _left + width; x += 1024) {
        final copy = Float32List(points.length);
        for (var i = 0; i < copy.length; i += 2) {
          copy[i] = points[i] - x;
          copy[i + 1] = points[i + 1] - y;
        }
        final runs = velloScreenRuns(
          width: math.min(1024, _left + width - x),
          height: math.min(1024, _top + height - y),
          words: commands,
          values: values,
          points: copy,
          counts: lengths,
        );
        draw(runs, x, y);
      }
    }
  }
}

void _benchmark(String name, _Scene scene) {
  final clock = Platform.isLinux
      ? ffi.DynamicLibrary.process().lookupFunction<ffi.Long Function(), int Function()>('clock')
      : null;
  void check(Uint32List? runs, int x, int y) {
    if (runs == null) fail('Raster rejected tile ($x, $y)');
  }

  final cpu = {true: <int>[], false: <int>[]};
  final wall = {true: <int>[], false: <int>[]};
  for (var round = -2; round < 9; round++) {
    for (final full in [round.isEven, round.isOdd]) {
      final watch = Stopwatch();
      final start = clock?.call();
      watch.start();
      scene.raster(full, check);
      watch.stop();
      final end = clock?.call();
      if (round < 0) continue;
      wall[full]!.add(watch.elapsedMicroseconds);
      if (start != null && end != null && start >= 0 && end >= start) cpu[full]!.add(end - start);
    }
  }
  for (final full in [true, false]) {
    final elapsed = wall[full]!..sort();
    final process = cpu[full]!..sort();
    debugPrint('$name ${full ? 'full' : 'culled'} n=${elapsed.length} '
        'medianWallUs=${elapsed[elapsed.length ~/ 2]} '
        'medianProcessCpuUs=${process.isEmpty ? 'unavailable' : process[process.length ~/ 2]}');
  }
}
