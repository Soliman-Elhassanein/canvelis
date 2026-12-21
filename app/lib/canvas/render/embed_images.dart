import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import '../../theme/brand.dart';

class EmbedImages {
  EmbedImages(this._read, {this.budget = defaultBudget});

  static const defaultBudget = 256 * 1024 * 1024;
  final int budget;
  final Uint8List? Function(int) _read;
  final _images = <(int, int), ui.Image>{};
  final _pending = <int, int>{};
  final _failed = <int>{};
  final _stored = <int, int>{};
  int _bytes = 0;
  bool _busy = false;
  bool _disposed = false;
  void Function()? onChanged;
  final _listeners = <void Function()>[];

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  bool failed(int id) => _failed.contains(id);

  ui.Image? lookup(int id, double side, double pixelRatio) {
    if (_disposed || failed(id)) return null;
    final limit = _stored[id] ?? 4096;
    var target = 1;
    while (target < side * pixelRatio && target < limit) {
      target *= 2;
    }
    target = math.min(target, limit);
    var best = 0;
    for (final (asset, size) in _images.keys) {
      if (asset != id) continue;
      if (best < target ? size > best : size >= target && size < best) {
        best = size;
      }
    }
    if (best < target) {
      _pending[id] = math.max(target, _pending[id] ?? 0);
      if (!_busy) unawaited(_drain());
    }
    if (best == 0) return null;
    final key = (id, best);
    final image = _images.remove(key)!;
    _images[key] = image;
    return image;
  }

  /// Draws the asset in [rect], or the damaged box. Pinned and floating embeds both draw here, so a
  /// switch between them reuses the same decoded image.
  void paint(
    ui.Canvas canvas,
    ui.Rect rect,
    int id, {
    required bool damaged,
    required double pixelRatio,
  }) {
    if (damaged || failed(id)) {
      canvas.save();
      canvas.clipRect(rect);
      canvas.drawRect(rect, ui.Paint()..color = BrandTokens.light.sheetPlain);
      final label = TextPainter(
        text: TextSpan(
          text: "This image can't be shown",
          style: TextStyle(fontSize: 14, color: BrandTokens.light.onSheet),
        ),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
      )..layout(maxWidth: math.min(240, rect.width));
      label.paint(
        canvas,
        rect.center - ui.Offset(label.width / 2, label.height / 2),
      );
      label.dispose();
      canvas.restore();
      return;
    }
    final image = lookup(id, rect.longestSide, pixelRatio);
    if (image == null) return;
    final source = ui.Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    );
    canvas.drawImageRect(
      image,
      source,
      rect,
      ui.Paint()..filterQuality = ui.FilterQuality.low,
    );
  }

  Future<void> _drain() async {
    _busy = true;
    while (_pending.isNotEmpty) {
      final id = _pending.keys.first;
      final target = _pending[id]!;
      ui.Image? image;
      try {
        image = await _decode(id, target);
      } catch (_) {
        _failed.add(id);
      }
      if (_disposed) {
        image?.dispose();
        return;
      }
      if (image != null) {
        final size = math.max(image.width, image.height);
        _images[(id, size)] = image;
        _bytes += image.width * image.height * 4;
        while (_bytes > budget) {
          final oldest = _images.remove(_images.keys.first)!;
          _bytes -= oldest.width * oldest.height * 4;
          oldest.dispose();
        }
      }
      if (failed(id) || _pending[id]! <= target || target >= _stored[id]!) {
        _pending.remove(id);
      }
      onChanged?.call();
      for (final listener in List<void Function()>.of(_listeners)) {
        listener();
      }
    }
    _busy = false;
  }

  Future<ui.Image> _decode(int id, int target) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(_read(id)!);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      final longest = _stored[id] = math.max(width, height);
      final scale = math.min(1.0, target / longest);
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (width * scale).round()),
        targetHeight: math.max(1, (height * scale).round()),
      );
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  void dispose() {
    _disposed = true;
    onChanged = null;
    _listeners.clear();
    _pending.clear();
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
  }
}
