import 'dart:async';
import 'dart:developer' show log;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_layout.dart';
import '../canvas/render/picture_memory.dart';
import '../canvas/render/vello_scheduler.dart';

const pdfTileSide = 1024;
const _wholePagePixels = 6000000;

typedef PdfRasterKey = ({int page, int width, int column, int row});
typedef RenderPdfArea = Future<Uint8List> Function(PdfRasterArea area, {bool Function()? wanted});

Future<ui.Image> pdfAreaImage(Uint8List pixels, PdfRasterArea area) {
  final image = Completer<ui.Image>();
  ui.decodeImageFromPixels(pixels, area.width, area.height, ui.PixelFormat.bgra8888, image.complete);
  return image.future;
}

class PdfRasters extends ChangeNotifier implements PictureFile {
  PdfRasters(this._render, this._sizes, this._order, {required this.memory}) {
    memory.join(this, onResume: _startWaiting, onWarning: () => _warnings++);
  }

  final RenderPdfArea _render;
  final List<PdfPageSize> _sizes;
  final WorkOrder _order;
  final PictureMemory memory;

  final _images = <PdfRasterKey, ui.Image>{};
  final _versions = <ui.Image, int>{};
  final _failed = <PdfRasterKey, int>{};
  final _wants = <Object, ({List<PdfRasterKey> inView, List<PdfRasterKey> near, bool trim})>{};
  late final _work = VelloScheduler<PdfRasterKey>(_order, _draw, maxActive: 1);
  Object? _lastOwner;
  int _bytes = 0;
  int _making = 0;
  int _warnings = 0;

  @override
  int get bytes => _bytes + _making;

  bool _shown(PdfRasterKey key) => _wants.values.any((want) => want.inView.contains(key));

  @override
  int get shownBytes => _images.entries.where((entry) => _shown(entry.key))
      .fold(_making, (sum, entry) => sum + entry.value.width * entry.value.height * 4);
  bool _disposed = false;

  int heightOf(int page, int width) => math.max(1, (width * _sizes[page].height / _sizes[page].width).round());

  int wholeWidth(int page, int width) {
    final shape = _sizes[page].height / _sizes[page].width;
    return math.max(1, math.min(width, math.sqrt(_wholePagePixels / shape).floor()));
  }

  PdfRasterKey wholeKey(int page, int width) => (page: page, width: wholeWidth(page, width), column: -1, row: -1);

  void want(Object owner, List<PdfRasterKey> inView, {List<PdfRasterKey> near = const [], bool trim = false}) {
    if (_disposed) return;
    final previous = _wants[owner];
    final unchanged = previous != null && previous.trim == trim &&
        listEquals(previous.inView, inView) && listEquals(previous.near, near);
    if (unchanged && _lastOwner == owner) {
      _order.start();
      return;
    }
    if (!unchanged) {
      _wants[owner] = (inView: inView.toList(growable: false), near: near.toList(growable: false), trim: trim);
    }
    if (trim || previous?.trim == true) _trim();
    _startWaiting(owner: owner);
  }

  bool _neededAsFallback(PdfRasterKey key) => key.column < 0 && _wants.values.any((want) =>
      want.inView.any((next) => next.page == key.page && next.column < 0 && !_images.containsKey(next)));

  void _trim({int? page}) {
    for (final key in _images.keys.toList()) {
      if (page != null && key.page != page) continue;
      if (_wanted(key)) continue;
      if (_neededAsFallback(key)) continue;
      _drop(key);
    }
  }

  void release(Object owner) {
    if (_disposed) return;
    if (_wants.remove(owner)?.trim == true) _trim();
    _startWaiting();
  }

  void _startWaiting({Object? owner}) {
    if (_failed.isNotEmpty) _failed.removeWhere((key, _) => !_wanted(key));
    final inView = [for (final want in _wants.values) ...want.inView.where(_canDraw)];
    final near = [for (final want in _wants.values) ...want.near.where(_canDraw)];
    _lastOwner = _work.running == 0 && inView.length + near.length <= _work.maxWaiting ? owner : null;
    _work.want(inView, near: near);
  }

  bool _missing(PdfRasterKey key) => !memory.hidden && versionOf(_images[key]) < pageVersion(key.page);

  bool _canDraw(PdfRasterKey key) => _missing(key) && (_failed[key] ?? 0) < 2;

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

  void redraw(int page) => redrawPages({page});

  Map<int, int> redrawPages(Set<int> pages) {
    final versions = {for (final page in pages) page: pageVersion(page) + 1};
    _redrawn.addAll(versions);
    _failed.removeWhere((key, _) => pages.contains(key.page));
    _startWaiting();
    return versions;
  }

  final _redrawn = <int, int>{};

  int pageVersion(int page) => _redrawn[page] ?? 0;

  int versionOf(ui.Image? image) => _versions[image] ?? -1;

  bool hasOlderImage(int page, int version) => _images.entries.any((entry) =>
      entry.key.page == page && versionOf(entry.value) < version);

  bool upToDate(int page) => !_wants.values.any((want) =>
      [...want.inView, ...want.near].any((key) => key.page == page && _missing(key)));

  bool _wanted(PdfRasterKey key) => _wants.values.any((want) => want.inView.contains(key) || want.near.contains(key));

  bool get _trimming => _wants.values.any((want) => want.trim);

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

  Future<void> _draw(PdfRasterKey key) async {
    while (!_disposed && _wanted(key) && _canDraw(key)) {
      final version = pageVersion(key.page);
      try {
        final area = areaOf(key);
        final old = _images[key];
        final extra = area.width * area.height * 4 - (old == null ? 0 : old.width * old.height * 4);
        final shown = _shown(key);
        final trim = _trimming;
        if (!memory.room(extra, shown ? Kept.shown : Kept.near) && !shown) return;
        final warnings = _warnings;
        bool keep() {
          if (_disposed || memory.hidden) return false;
          if (_shown(key)) return true;
          if (_warnings != warnings || memory.used > memory.limit) return false;
          return _wanted(key) || !trim && (!_trimming || _neededAsFallback(key));
        }

        _making = extra;
        final pixels = await _render(area, wanted: () => !_disposed && !memory.hidden && _wanted(key));
        if (version != pageVersion(key.page)) continue;
        if (!keep()) return;
        final image = await pdfAreaImage(pixels, area);
        if (version != pageVersion(key.page)) {
          image.dispose();
          continue;
        }
        if (!keep()) {
          image.dispose();
          return;
        }
        _making = 0;
        _failed.remove(key);
        _drop(key, replacing: true);
        _images[key] = image;
        _versions[image] = version;
        if (key.column < 0 && (trim || _trimming)) _trim(page: key.page);
        _bytes += image.width * image.height * 4;
        memory.room(0, _shown(key) ? Kept.shown : Kept.near);
        _evictionPending = false;
        notifyListeners();
      } catch (error, stack) {
        if (_disposed || memory.hidden || !_wanted(key)) return;
        if (version != pageVersion(key.page)) continue;
        log('Drawing a PDF page failed', error: error, stackTrace: stack);
        _failed[key] = (_failed[key] ?? 0) + 1;
        return;
      } finally {
        _lastOwner = null;
        _making = 0;
      }
    }
  }

  bool _evictionPending = false;

  void _drop(PdfRasterKey key, {bool replacing = false}) {
    final image = _images.remove(key);
    if (image == null) return;
    final version = _versions.remove(image)!;
    _bytes -= image.width * image.height * 4;
    image.dispose();
    if (_disposed || replacing || _evictionPending || version == pageVersion(key.page)) return;
    _evictionPending = true;
    scheduleMicrotask(() {
      if (!_evictionPending || _disposed) return;
      _evictionPending = false;
      notifyListeners();
    });
  }

  @override
  void letGo(Kept rank, int bytes) {
    _lastOwner = null;
    final most = _bytes - bytes;
    for (final key in _images.keys.toList()) {
      if (_bytes <= most) return;
      final kept = _shown(key) ? Kept.shown : _wanted(key) ? Kept.near : Kept.spare;
      if (kept == rank) _drop(key);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    memory.leave(this);
    _work.close();
    _lastOwner = null;
    _wants.clear();
    _images.keys.toList().forEach(_drop);
    super.dispose();
  }
}
