import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _phases = [0.0, 0.25, 0.5, 0.75];
const _pitch = 208;
const _margin = 40;
const _white = Color(0xFFFFFFFF);

Future<Uint8List> _flutter(Size size, double ratio, List<RRect> cards, List<BoxShadow> layers,
    {bool clip = true}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..scale(ratio);
  if (layers.length > 1) canvas.drawRect(Offset.zero & size, Paint()..color = _white);
  for (final card in cards) {
    canvas.save();
    if (clip) {
      canvas.clipPath(Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(Offset.zero & size)
        ..addRRect(card));
    }
    for (final layer in layers) {
      canvas.drawRRect(card.inflate(layer.spreadRadius).shift(layer.offset), layer.toPaint());
    }
    canvas.restore();
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage((size.width * ratio).round(), (size.height * ratio).round())
      .whenComplete(picture.dispose);
  return (await image.toByteData().whenComplete(image.dispose))!.buffer.asUint8List();
}

enum _Placement { original, snapped, balanced }

Offset _rounding(Offset point) => Offset(point.dx.roundToDouble(), point.dy.roundToDouble()) - point;

Offset _shift(RRect card, BoxShadow layer, double ratio, _Placement placement) {
  final cast = card.inflate(layer.spreadRadius).shift(layer.offset).outerRect;
  final start = _rounding(cast.topLeft * ratio);
  return switch (placement) {
    _Placement.original => Offset.zero,
    _Placement.snapped => start,
    _Placement.balanced => (start + _rounding(cast.bottomRight * ratio) +
        _rounding(card.outerRect.topLeft * ratio) + _rounding(card.outerRect.bottomRight * ratio)) / 4,
  };
}

Future<Uint8List> _cpu(Size size, double ratio, List<RRect> cards, List<BoxShadow> layers, _Placement placement) async {
  final canvas = VelloCanvas(size, ratio, (_) => throw StateError('unexpected image'));
  if (layers.length > 1) canvas.drawRect(Offset.zero & size, Paint()..color = _white);
  for (final card in cards) {
    for (final layer in layers) {
      final shift = _shift(card, layer, ratio, placement);
      canvas.drawCardShadow(card, shift == Offset.zero ? layer : layer.copyWith(offset: layer.offset + shift / ratio));
    }
  }
  final scene = canvas.finish();
  if (scene == null) fail('Shadow recording refused: ${canvas.refused}');
  final raster = await core.velloCompose(width: scene.width, height: scene.height, words: scene.words,
      values: scene.values, points: scene.points, counts: scene.counts, preferGpu: false);
  if (raster == null) fail('CPU shadow composition failed');
  expect(raster.gpu, isFalse);
  expect((raster.width, raster.height), (scene.width, scene.height));
  return raster.pixels;
}

final _normalQuantile = _alphaQuantiles();

List<double> _alphaQuantiles() {
  final values = List<double>.filled(256, 0);
  const step = 1 / 4096;
  var probability = 0.5, z = 0.0;
  for (var a = 128; a < 255; a++) {
    final target = a / 255;
    while (probability < target) {
      final mid = z + step / 2;
      probability += step * math.exp(-mid * mid / 2) / math.sqrt(2 * math.pi);
      z += step;
    }
    final quantile = z - (probability - target) * math.sqrt(2 * math.pi) * math.exp(z * z / 2);
    values[a] = quantile;
    values[255 - a] = -quantile;
  }
  return values;
}

class _Profile {
  double weight = 0, z = 0, distance = 0, zz = 0, zd = 0;

  void add(int alpha, double outward) {
    if (alpha == 0 || alpha == 255) return;
    final q = _normalQuantile[alpha];
    final w = math.exp(-q * q);
    weight += w;
    z += w * q;
    distance += w * outward;
    zz += w * q * q;
    zd += w * q * outward;
  }

  double get sigma => (z * distance - weight * zd) / (weight * zz - z * z);
  double get shift => (distance + sigma * z) / weight;

  @override
  String toString() => '${shift.toStringAsFixed(2)}/${sigma.toStringAsFixed(2)}';
}

enum _Side { left, right, top, bottom }

void _profiles(List<Uint8List> images, Uint8List uncut, int width, double ratio, List<RRect> cards, BoxShadow shadow) {
  final margin = (_margin * ratio).round();
  for (final side in _Side.values) {
    final horizontal = side == _Side.left || side == _Side.right;
    final negative = side == _Side.left || side == _Side.top;
    final fits = List.generate(images.length, (_) => List.generate(_phases.length, (_) => _Profile()));
    final full = List.generate(_phases.length, (_) => _Profile());
    final positions = List.filled(_phases.length, 0.0);
    final visible = List.filled(_phases.length, 0.0);
    final predictions = List.generate(_Placement.values.length + 2, (_) => List.filled(_phases.length, 0.0));
    for (final card in cards) {
      final edge = (switch (side) {
        _Side.left => card.left,
        _Side.right => card.right,
        _Side.top => card.top,
        _Side.bottom => card.bottom,
      }) * ratio;
      final cast = edge + (horizontal ? shadow.offset.dx : shadow.offset.dy) * ratio;
      final phase = ((cast % 1) * _phases.length).round() % _phases.length;
      final clipPhase = ((edge % 1) * _phases.length).round() % _phases.length;
      final middle = ((horizontal ? card.center.dy : card.center.dx) * ratio).floor();
      int alphaAt(int pixel) => 4 * (horizontal ? middle * width + pixel : pixel * width + middle) + 3;
      final start = negative ? edge.floor() - 1 : edge.ceil();
      final sign = negative ? -1 : 1;
      final boundary = alphaAt(clipPhase == 0 ? start : start - sign);
      expect(uncut[boundary], greaterThan(0));
      visible[clipPhase] += images.first[boundary] / uncut[boundary] / _phases.length;
      final available = negative || edge == edge.ceil() ? margin : margin - 1;
      for (var n = -margin; n < available; n++) {
        final pixel = start + sign * n;
        final outward = (pixel + 0.5 - cast) * sign;
        final alpha = alphaAt(pixel);
        full[phase].add(uncut[alpha], outward);
        final hardCoverage = (0.5 - outward).clamp(0.0, 1.0);
        positions[phase] += (uncut[alpha] / 255 - hardCoverage) / _phases.length;
        if (n < 0) continue;
        for (var i = 0; i < images.length; i++) {
          fits[i][phase].add(images[i][alpha], outward);
        }
      }
      for (final placement in _Placement.values) {
        final shift = _shift(card, shadow, ratio, placement);
        predictions[placement.index][phase] += sign * (horizontal ? shift.dx : shift.dy) / _phases.length;
      }
      predictions[_Placement.values.length][phase] += sign * (cast.round() - cast) / _phases.length;
      final bounds = card.shift(shadow.offset).outerRect;
      final origin = (horizontal ? bounds.left : bounds.top) * ratio;
      final length = (horizontal ? bounds.width : bounds.height) * ratio;
      final aligned = origin.round() + (negative ? 0 : length.round());
      predictions.last[phase] += sign * (aligned - cast) / _phases.length;
    }
    for (final fit in [...full, ...fits.expand((row) => row)]) {
      expect(fit.sigma, greaterThan(0), reason: 'missing blur profile on ${side.name}');
      expect(fit.shift.isFinite, isTrue);
    }
    String residual(List<double> model) {
      final errors = [for (var i = 0; i < model.length; i++) positions[i] - model[i]];
      final bias = errors.reduce((a, b) => a + b) / errors.length;
      final sum = errors.fold<double>(0, (s, e) => s + (e - bias) * (e - bias));
      return '${bias.toStringAsFixed(2)}/${math.sqrt(sum / errors.length).toStringAsFixed(2)}';
    }
    String values(List<double> row) => row.map((v) => v.toStringAsFixed(2)).join(',');
    debugPrint('${side.name} outwardShift/sigma px Flutter=${fits[0]} CPU=${fits[1]} snapped=${fits[2]} '
        'balanced=${fits[3]} uncut=$full');
    debugPrint('${side.name} uncutAreaShift=[${values(positions)}] bias/rms=${predictions.map(residual).join(' ')} '
        'clipVisible=[${values(visible)}]');
  }
}

class _Errors {
  int samples = 0, original = 0, snapped = 0, peak = 0, snappedPeak = 0;

  void add(int before, int after) {
    samples++;
    original += before;
    snapped += after;
    peak = math.max(peak, before);
    snappedPeak = math.max(snappedPeak, after);
  }

  String get verdict => snapped < original ? '+' : snapped > original ? '-' : '=';

  @override
  String toString() => '${(original / samples).toStringAsFixed(3)}→${(snapped / samples).toStringAsFixed(3)} '
      'peak=$peak→$snappedPeak';
}

List<List<int>> _compare(List<Uint8List> images, int pitch, List<RRect> cards, double ratio, String label,
    List<BoxShadow> layers, _Placement placement) {
  final [flutter, cpu, snapped] = images;
  final width = pitch * _phases.length;
  final totals = [_Errors(), _Errors()];
  final verdicts = [StringBuffer(), StringBuffer()];
  final scores = [<int>[], <int>[]];
  for (final (cell, card) in cards.indexed) {
    final local = [_Errors(), _Errors()];
    final left = cell % _phases.length * pitch, top = cell ~/ _phases.length * pitch;
    final aligned = layers.every((layer) {
      final cast = (card.outerRect.topLeft + layer.offset) * ratio;
      if (cast.dx != cast.dx.round() || cast.dy != cast.dy.round()) return false;
      if (placement == _Placement.snapped) return true;
      final bounds = card.outerRect;
      return [bounds.left, bounds.top, bounds.right, bounds.bottom].every((v) => v * ratio == (v * ratio).round());
    });
    final middle = ((top + pitch ~/ 2) * width + left + pitch ~/ 2) * 4;
    final sample = ((top + pitch ~/ 2) * width + left + (_margin * ratio).round() - 1) * 4;
    for (final image in images) {
      if (layers.length == 1) {
        expect(image[middle + 3], 0);
        expect(image[sample + 3], greaterThan(0), reason: '$label cell=$cell missing shadow');
      } else {
        expect(image[middle], 255);
        expect(image[sample], lessThan(255), reason: '$label cell=$cell missing shadow on paper');
      }
    }
    final radius = card.tlRadiusX;
    final x1 = (card.left + radius) * ratio, x2 = (card.right - radius) * ratio;
    final y1 = (card.top + radius) * ratio, y2 = (card.bottom - radius) * ratio;
    for (var y = top; y < top + pitch; y++) {
      final endY = y + 0.5 < y1 || y + 0.5 > y2;
      for (var x = left; x < left + pitch; x++) {
        final endX = x + 0.5 < x1 || x + 0.5 > x2;
        if (!endX && !endY) continue;
        final region = endX && endY ? 1 : 0;
        final index = (y * width + x) * 4;
        var before = 0, after = 0;
        for (var i = index; i < index + 4; i++) {
          if (aligned && cpu[i] != snapped[i]) fail('$label aligned cast changed at ($x,$y)');
          before = math.max(before, (flutter[i] - cpu[i]).abs());
          after = math.max(after, (flutter[i] - snapped[i]).abs());
        }
        totals[region].add(before, after);
        local[region].add(before, after);
      }
    }
    for (var i = 0; i < local.length; i++) {
      if (cell > 0 && cell % _phases.length == 0) verdicts[i].write('/');
      verdicts[i].write(local[i].verdict);
      scores[i].add(local[i].snapped);
    }
  }
  debugPrint('$label ${placement.name} mean max RGBA gap edges=${totals[0]} ${verdicts[0]} corners=${totals[1]} ${verdicts[1]}');
  return scores;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  testWidgets('CPU card shadows across physical phases and blur widths', (tester) async {
    expect(debugDisableShadows, isFalse, reason: 'the Flutter reference must include the blur');
    final layers = BrandTokens.light.pillShadows;
    final size = Size.square((_pitch * _phases.length).toDouble());
    debugPrint('Card phases x columns/y rows $_phases, + improved, - worse, = unchanged after cast snapping');
    debugPrint('Opaque profiles by cast phase $_phases fit distance = shift - sigma * inverseNormal(alpha / 255)');
    debugPrint('A nearest-pixel cast predicts right/bottom shifts [0, -0.25, 0.5, 0.25] and opposite left/top shifts');
    debugPrint('Balanced translates only the cast by the mean rounding error of both cast and clip bounds per axis');
    debugPrint('Uncut area shift integrates alpha minus hard coverage. Bias/centered RMS models in order: '
        'original, snapped origin, balanced, independently rounded edge, rounded origin plus rounded extent');
    debugPrint('Clip visible by card phase $_phases. Expected left/top [1,.25,.5,.75], right/bottom [1,.75,.5,.25]');
    for (final ratio in [1.0, 1.5, 2.0]) {
      final pitch = (_pitch * ratio).round();
      for (final inset in [Offset.zero, const Offset(0.5, 0.25)]) {
        final extent = Size(128 - inset.dx / ratio, 128 - inset.dy / ratio);
        final cards = [
          for (final (row, y) in _phases.indexed)
            for (final (column, x) in _phases.indexed)
              RRect.fromRectAndRadius(Offset(column * _pitch + _margin + x / ratio,
                  row * _pitch + _margin + y / ratio) & extent, pillRadius),
        ];
        for (final group in [
          for (final shadow in layers) ...[
            [shadow.copyWith(color: _white)],
            [shadow],
          ],
          layers,
        ]) {
          final images = [
            await _flutter(size, ratio, cards, group),
            for (final placement in _Placement.values) await _cpu(size, ratio, cards, group, placement),
          ];
          final layer = group.first;
          final label = group.length == 1 ? 'sigmaPx=${layer.blurSigma * ratio} color=${layer.color}' : 'both on white';
          List<List<int>> scores(_Placement placement) => _compare(
              [images[0], images[1], images[placement.index + 1]], pitch, cards, ratio,
              'DPR=$ratio sizePx=${extent.width * ratio}x${extent.height * ratio} $label', group, placement);
          final snapped = scores(_Placement.snapped);
          final balanced = scores(_Placement.balanced);
          String changes(int region) {
            final deltas = [for (final (i, score) in balanced[region].indexed) score - snapped[region][i]];
            return '${deltas.where((d) => d < 0).length}/${deltas.where((d) => d > 0).length}';
          }
          debugPrint('Balanced vs snapped improved/regressed phases edges=${changes(0)} corners=${changes(1)}');
          if (group.length == 1 && layer.color == _white) {
            final uncut = await _flutter(size, ratio, cards, group, clip: false);
            _profiles(images, uncut, pitch * _phases.length, ratio, cards, layer);
          }
        }
      }
    }
  });
}
