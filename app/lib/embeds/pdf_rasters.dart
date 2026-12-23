import 'dart:async';
import 'dart:developer' show log;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_layout.dart';

const pdfTileSide = 1024;
const _wholePagePixels = 6000000;

typedef PdfRasterKey = ({int page, int width, int column, int row});
typedef RenderPdfArea = Future<Uint8List> Function(PdfRasterArea area, {bool Function()? wanted});

Future<ui.Image> pdfAreaImage(Uint8List pixels, PdfRasterArea area) {
  final image = Completer<ui.Image>();
  ui.decodeImageFromPixels(pixels, area.width, area.height, ui.PixelFormat.bgra8888, image.complete);
  return image.future;
}

class PdfRasters extends ChangeNotifier {
  PdfRasters(this._render, this._sizes, {this.budget = 64 << 20});

  final RenderPdfArea _render;
  final List<PdfPageSize> _sizes;
  final int budget;

  final _images = <PdfRasterKey, ui.Image>{};
  final _stale = <PdfRasterKey>{};
  final _failed = <PdfRasterKey>{};
  final _wants = <Object, List<PdfRasterKey>>{};
  int _bytes = 0;
  bool _busy = false;
  bool _disposed = false;

  int heightOf(int page, int width) => math.max(1, (width * _sizes[page].height / _sizes[page].width).round());

  int wholeWidth(int page, int width) {
    final shape = _sizes[page].height / _sizes[page].width;
    return math.max(1, math.min(width, math.sqrt(_wholePagePixels / shape).floor()));
  }

  PdfRasterKey wholeKey(int page, int width) => (page: page, width: wholeWidth(page, width), column: -1, row: -1);

  void want(Object owner, List<PdfRasterKey> keys) {
    if (_disposed) return;
    _wants[owner] = keys;
    if (!_busy) unawaited(_drain());
  }

  void release(Object owner) {
    _wants.remove(owner);
    _trim();
  }

  ui.Image? whole(int page, int width) {
    final exact = _images[wholeKey(page, width)];
    if (exact != null) return exact;
    MapEntry<PdfRasterKey, ui.Image>? best;
    for (final entry in _images.entries) {
      if (entry.key.page != page || entry.key.column >= 0) continue;
      if (best == null || (entry.key.width - width).abs() < (best.key.width - width).abs()) best = entry;
    }
    return best?.value;
  }

  ui.Image? tile(PdfRasterKey key) => _images[key];

  void redraw(int page) {
    _stale.addAll(_images.keys.where((key) => key.page == page));
    _redrawn[page] = (_redrawn[page] ?? 0) + 1;
    if (!_busy) unawaited(_drain());
  }

  final _redrawn = <int, int>{};

  bool upToDate(int page) => !_wants.values.any((keys) => keys.any((key) =>
      key.page == page && !_failed.contains(key) && (!_images.containsKey(key) || _stale.contains(key))));

  bool _wanted(PdfRasterKey key) => _wants.values.any((keys) => keys.contains(key));

  PdfRasterKey? _next() {
    for (final keys in _wants.values) {
      for (final key in keys) {
        if (!_failed.contains(key) && (!_images.containsKey(key) || _stale.contains(key))) return key;
      }
    }
    return null;
  }

  PdfRasterArea areaOf(PdfRasterKey key) {
    final height = heightOf(key.page, key.width);
    if (key.column < 0) {
      return (page: key.page, pageWidth: key.width, pageHeight: height, left: 0, top: 0, width: key.width, height: height);
    }
    final left = key.column * pdfTileSide;
    final top = key.row * pdfTileSide;
    return (
      page: key.page,
      pageWidth: key.width,
      pageHeight: height,
      left: left,
      top: top,
      width: math.min(pdfTileSide, key.width - left),
      height: math.min(pdfTileSide, height - top),
    );
  }

  Future<void> _drain() async {
    _busy = true;
    while (!_disposed) {
      final key = _next();
      if (key == null) break;
      final version = _redrawn[key.page];
      try {
        final area = areaOf(key);
        final image = await pdfAreaImage(await _render(area, wanted: () => !_disposed && _wanted(key)), area);
        if (_disposed) {
          image.dispose();
          return;
        }
        _drop(key);
        _images[key] = image;
        _bytes += image.width * image.height * 4;
        if (version != _redrawn[key.page]) _stale.add(key);
        _trim();
        notifyListeners();
      } catch (error, stack) {
        if (_disposed || !_wanted(key)) continue;
        log('Drawing a PDF page failed', error: error, stackTrace: stack);
        _failed.add(key);
      }
    }
    _busy = false;
  }

  void _drop(PdfRasterKey key) {
    _stale.remove(key);
    final image = _images.remove(key);
    if (image == null) return;
    _bytes -= image.width * image.height * 4;
    image.dispose();
  }

  void _trim() {
    for (final key in _images.keys.toList()) {
      if (_bytes <= budget) return;
      if (!_wanted(key)) _drop(key);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _wants.clear();
    _images.keys.toList().forEach(_drop);
    super.dispose();
  }
}
