import 'dart:ui';

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart' hide Image;

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../pdf_links.dart';
import '../canvas/app/pdf_pages.dart';
import 'pdf_pages_view.dart';
import 'pdf_reading.dart';

typedef _Sheet = ({Rect page, Rect visible, int index, int number, Image image, int version});

class PdfBatch {
  PdfBatch([this._wanted]);

  final bool Function()? _wanted;
  bool overBudget = false;
  bool _valid() => (_wanted?.call() ?? true) && _pages.every((page) => page._unchanged());

  final _sources = <String, ({PdfStamp stamp, bool Function() current})>{};
  final _pages = <PdfExcerpt>[];
  int _remaining = 256 * 1024;
  bool _standalone = false;

  Future<bool> check(Future<bool> Function() current) async {
    if (_standalone || !_valid()) return false;
    if (current is Future<bool> Function({PdfBatch? batch})) return current(batch: this);
    if (_pages.isNotEmpty) return false;
    _standalone = true;
    return current();
  }

  Future<bool> _prepare(PdfExcerpt page, bool Function()? wanted) async {
    bool valid() => (wanted?.call() ?? true) && _valid() && page._unchanged();
    if (!valid()) return false;
    final path = page._reading.pdf.path;
    final stamp = page._stamp;
    final source = _sources[path];
    if (source == null) {
      if (stamp.length <= 0 || stamp.length > _remaining) {
        overBudget = true;
        return false;
      }
      _remaining -= stamp.length;
      final current = await preparePdfSelection(path, stamp, wanted: valid);
      if (current == null || !valid()) return false;
      _sources[path] = (stamp: stamp, current: current);
    } else if (source.stamp != stamp) {
      return false;
    }
    _pages.add(page);
    return true;
  }

  bool current() {
    try {
      return _valid() && _sources.values.every((source) => source.current());
    } catch (_) {
      return false;
    }
  }
}

class PdfExcerpt {
  PdfExcerpt._(this._reading, this._first, this._last, this._name, this._stillOpen)
    : _stamp = _reading.pdf.stamp,
      _revision = pdfSelectionRevision(_reading.pdf.path);

  final PdfReading _reading;
  final _Sheet _first;
  final _Sheet _last;
  final String _name;
  String get label => _first == _last
      ? '$_name · p. ${_first.number + 1}'
      : '$_name · pp. ${_first.number + 1}–${_last.number + 1}';
  final bool Function() _stillOpen;
  final PdfStamp _stamp;
  final Object? _revision;

  static _Sheet? _at(PdfReading reading, RenderBox canvas, Offset point) {
    final box = reading.viewKey.currentContext?.findRenderObject();
    final scroll = reading.scroll;
    final pdf = reading.pdf;
    final rasters = pdf.rasters;
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        scroll == null ||
        rasters == null ||
        pdf.closed ||
        pdf.retired ||
        pdf.trouble != null ||
        reading.panelOpen ||
        reading.column ||
        reading.finder != null ||
        !reading.picker.isEmpty ||
        reading.marking.note != null ||
        reading.marking.edit != null) {
      return null;
    }
    Rect place(Rect rect) => Rect.fromPoints(
      canvas.globalToLocal(box.localToGlobal(rect.topLeft)),
      canvas.globalToLocal(box.localToGlobal(rect.bottomRight)),
    );
    final clip = reading.sheetClip?.call();
    final bounds = Offset.zero & box.size;
    final clipped = clip == null ? bounds : bounds.intersect(clip);
    if (clipped.isEmpty || !clipped.isFinite) return null;
    final window = place(clipped);
    for (final spot in scroll.visible) {
      final page = place(pdfPageRect(spot, reading.pixelRatio));
      final visible = page.intersect(window).deflate(2);
      if (!visible.contains(point)) continue;
      final number = scroll.layout.pages[spot.index];
      final width = (spot.width * reading.pixelRatio).round();
      final image = rasters.whole(number, width);
      if (image == null ||
          image.width != rasters.wholeWidth(number, width) ||
          !rasters.upToDate(number) ||
          rasters.versionOf(image) != rasters.pageVersion(number) ||
          pdf.undrawn.isNotEmpty ||
          reading.marking.drawnOver(number).isNotEmpty) {
        return null;
      }
      return (page: page, visible: visible, index: spot.index, number: number, image: image, version: rasters.pageVersion(number));
    }
    return null;
  }

  static PdfExcerpt? start(PdfReading? reading, RenderBox canvas, Offset point, bool Function() stillOpen) {
    if (reading == null) return null;
    final sheet = _at(reading, canvas, point);
    if (sheet == null) return null;
    final name = pdfFileName(reading.pdf.path).replaceFirst(RegExp(r' [0-9a-f]{8}\.pdf$'), '.pdf');
    if (!name.toLowerCase().endsWith('.pdf') ||
        name.length > 255 ||
        name.contains(RegExp(r'[:?#\x00-\x1f\u202a-\u202e\u2066-\u2069]'))) {
      return null;
    }
    return PdfExcerpt._(reading, sheet, sheet, name, stillOpen);
  }

  PdfExcerpt? textRange(RenderBox canvas, Rect area) {
    if (!_unchanged()) return null;
    final first = _at(_reading, canvas, area.topLeft);
    final last = _at(_reading, canvas, area.bottomRight);
    if (first == null || last == null || first != _first && last != _first) return null;
    if (first == last) return this;
    if (last.index != first.index + 1 || last.number != first.number + 1 ||
        first.page.bottom > last.page.top ||
        first.visible.bottom != first.page.bottom - 2 || last.visible.top != last.page.top + 2) {
      return null;
    }
    return PdfExcerpt._(_reading, first, last, _name, _stillOpen);
  }

  bool _clean(_Sheet sheet) =>
      _reading.pdf.rasters?.pageVersion(sheet.number) == sheet.version &&
      _reading.marking.drawnOver(sheet.number).isEmpty;

  bool _unchanged() =>
      _stillOpen() &&
      _revision != null &&
      pdfSelectionRevision(_reading.pdf.path) == _revision &&
      _reading.pdf.undrawn.isEmpty &&
      !_reading.pdf.closed &&
      !_reading.pdf.retired &&
      _reading.pdf.stamp == _stamp &&
      _clean(_first) &&
      (_last == _first || _clean(_last));

  bool visible(RenderBox canvas, Rect area) =>
      _unchanged() &&
      _first.visible.contains(area.topRight) &&
      _last.visible.contains(area.bottomLeft) &&
      _at(_reading, canvas, area.topLeft) == _first &&
      _at(_reading, canvas, area.bottomRight) == _last;

  Future<bool> current({PdfBatch? batch, bool Function()? wanted}) async {
    try {
      final checks = batch ?? PdfBatch();
      return await checks._prepare(this, wanted) && (batch != null || checks.current());
    } catch (_) {
      return false;
    }
  }

  Future<String?> text(Rect area, double ratio, Offset origin, Image image, {bool Function()? wanted}) async {
    bool valid() => (wanted?.call() ?? true) && _unchanged();
    if (!valid()) return null;
    final pixels = await image.toByteData();
    if (pixels == null || !valid()) return null;
    final result = StringBuffer();
    final selected = <Rect>[];
    var inspected = 0;
    final range = _first != _last;
    for (final sheet in [_first, if (range) _last]) {
      final source = await plainPdfText(_reading.pdf.path, sheet.number, wanted: valid);
      if (source == null || !valid()) return null;
      final before = result.length;
      var skipped = false;
      var space = true;
      for (var i = 0; i < source.length; i++) {
        final char = source.chars[i];
        if (char == 32 || char == 10 || char == 13) {
          space = true;
          continue;
        }
        final glyph = pdfPartRect(source.box(i), sheet.page);
        if (!glyph.isFinite || glyph.isEmpty) return null;
        if (!area.contains(glyph.center)) {
          if (range && sheet == _first && result.isNotEmpty) return null;
          if (range && sheet == _last) skipped = true;
          space = true;
          continue;
        }
        if (skipped ||
            !sheet.visible.contains(glyph.topLeft) ||
            !sheet.visible.contains(glyph.bottomRight) ||
            !area.contains(glyph.topLeft) ||
            !area.contains(glyph.bottomRight) ||
            char < 33 ||
            char > 126 ||
            result.length + (space ? 2 : 1) > 2048 ||
            selected.any((other) => other.deflate(.5).overlaps(glyph))) {
          return null;
        }
        final inner = Rect.fromLTRB(
          glyph.left * ratio,
          glyph.top * ratio,
          glyph.right * ratio,
          glyph.bottom * ratio,
        ).shift(-origin);
        inspected += inner.width.ceil() * inner.height.ceil();
        if (inspected > 4000000) return null;
        var ink = false;
        for (var y = inner.top.ceil(); y < inner.bottom.floor() && !ink; ++y) {
          for (var x = inner.left.ceil(); x < inner.right.floor(); ++x) {
            final offset = (y * image.width + x) * 4;
            if (pixels.getUint8(offset) < 160 && pixels.getUint8(offset + 1) < 160 && pixels.getUint8(offset + 2) < 160) {
              ink = true;
              break;
            }
          }
        }
        if (!ink) return null;
        if (space && result.isNotEmpty) result.write(result.length == before ? '\n' : ' ');
        result.writeCharCode(char);
        selected.add(glyph);
        space = false;
      }
      if (result.length == before) return null;
    }
    return result.toString();
  }
}
