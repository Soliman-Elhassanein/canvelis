import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show IconData, Icons;
import 'package:flutter/painting.dart';

import '../../src/rust/api.dart' show EmbedFrame, EmbedKind, EmbedListItem, FloatingEmbedOut;
import '../../theme/brand.dart';
import 'frame_owner.dart';
import 'vello_scheduler.dart';

extension PinnedPicture on EmbedFrame {
  bool get pdf => kind == EmbedKind.pdf;
  int get picture => pdf ? ~id : assetId;
}

extension EmbedKindName on EmbedKind {
  String get noun => switch (this) {
    EmbedKind.image => 'image',
    EmbedKind.pdf => 'PDF',
    EmbedKind.web => 'website',
    EmbedKind.text => 'text box',
  };

  IconData get icon => switch (this) {
    EmbedKind.image => Icons.image_outlined,
    EmbedKind.pdf => Icons.picture_as_pdf_outlined,
    EmbedKind.web => Icons.language,
    EmbedKind.text => Icons.title,
  };

  bool get windowed => this == EmbedKind.pdf || this == EmbedKind.web;

  String get title => '${noun[0].toUpperCase()}${noun.substring(1)}';
}

extension ListedPicture on EmbedListItem {
  bool get pdf => kind == EmbedKind.pdf;
  int get picture => pdf ? ~id : assetId;
}

extension FloatingPicture on FloatingEmbedOut {
  bool get pdf => kind == EmbedKind.pdf;
  int get picture => pdf ? ~id : assetId;
}

class EmbedImages {
  EmbedImages(this._read, {this.frames, this.budget = defaultBudget});

  static const defaultBudget = 256 * 1024 * 1024;
  final FrameOwner? frames;
  final int budget;
  final Uint8List? Function(int) _read;
  final _images = <(int, int), ui.Image>{};
  final _pending = <int, int>{};
  final _failed = <int>{};
  final _stored = <int, int>{};
  int _bytes = 0;
  late final _work = VelloScheduler<int>(frames?.work ?? WorkOrder(), _fill, maxActive: 1);
  Set<int>? _inView;
  Set<int> _listed = const {};
  bool _disposed = false;
  final _drawnAgain = <int>{};
  final _outdated = <int>{};
  void Function()? onChanged;
  Future<ui.Image?> Function(int id, int side)? drawPdf;
  final _listeners = <void Function()>[];

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  bool failed(int id) => _failed.contains(id);

  bool has(int id) => !_outdated.contains(id) && _held(id).isNotEmpty;

  List<(int, int)> _held(int id) => _images.keys.where((key) => key.$1 == id).toList();

  void forgetPdf(int id) {
    final picture = ~id;
    _failed.remove(picture);
    if (_work.isRunning(picture)) _drawnAgain.add(picture);
    if (_held(picture).isNotEmpty) _outdated.add(picture);
    _announce(picture);
  }

  void _drop((int, int) key) {
    final image = _images.remove(key)!;
    _bytes -= image.width * image.height * 4;
    image.dispose();
  }

  void follow(Set<int> inView, {Set<int> listed = const {}}) {
    _inView = inView;
    _listed = listed;
    _startWaiting();
  }

  bool _isInView(int id) => _inView?.contains(id) ?? true;

  void _startWaiting() => _work.want(
    _pending.keys.where(_isInView),
    later: _pending.keys.where(_listed.contains),
  );

  void _announce(int id) {
    frames?.changed(id < 0 ? FrameReason.pdfPage : FrameReason.image);
    onChanged?.call();
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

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
    if (best < target || _outdated.contains(id)) {
      _pending[id] = math.max(target, _pending[id] ?? 0);
      _startWaiting();
    }
    if (best == 0) return null;
    final key = (id, best);
    final image = _images.remove(key)!;
    _images[key] = image;
    return image;
  }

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
          text: id < 0 ? "This PDF can't be shown" : "This image can't be shown",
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

  Future<void> _fill(int id) async {
    while (_isInView(id) || _listed.contains(id)) {
      final target = _pending[id];
      if (target == null) return;
      ui.Image? image;
      try {
        image = id < 0 ? await _drawPdf(id, target) : await _decode(id, target);
      } catch (_) {
        _failed.add(id);
      }
      if (_disposed) {
        image?.dispose();
        return;
      }
      if (_drawnAgain.remove(id) || (_outdated.contains(id) && _pending[id]! > target)) {
        image?.dispose();
        _failed.remove(id);
        continue;
      }
      if (image != null) {
        if (_outdated.remove(id)) _held(id).forEach(_drop);
        final size = math.max(image.width, image.height);
        _images[(id, size)] = image;
        _bytes += image.width * image.height * 4;
        while (_bytes > budget) {
          _drop(_images.keys.first);
        }
      }
      if (failed(id) || _pending[id]! <= target || target >= _stored[id]!) {
        _pending.remove(id);
      }
      _announce(id);
    }
  }

  Future<ui.Image?> _drawPdf(int id, int target) async {
    _stored[id] = 4096;
    final image = await drawPdf?.call(~id, target);
    if (image == null) _failed.add(id);
    return image;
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
    _work.close();
    _listeners.clear();
    _pending.clear();
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
  }
}
