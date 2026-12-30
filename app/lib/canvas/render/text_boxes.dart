import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../src/rust/api.dart' show EmbedFrame, TextEmbed, TypedPageOut, imageAssetInfo, textEmbed, typedPage;
import 'picture_memory.dart';
import 'pinned_card.dart';
import 'text_box.dart';
import 'typed_page_layout.dart';
import 'vello_compose.dart' show VelloImageIds;

const _mostDrawnDirectly = 100;
const _paintsUntilSharp = 8;
const _paintsKept = 64;
const _longestSide = 8192;
const _previewMaxSide = 256.0;

class TextBoxes implements PictureFile {
  TextBoxes({
    this.round = false,
    TextEmbed? Function(int)? read,
    TypedPageOut? Function(int)? readPage,
    PageImageInfo Function(int)? readImageInfo,
    PictureMemory? memory,
    this._visible,
  }) : _read = read ?? _fromCanvas,
       _readPage = readPage ?? _pageFromCanvas,
       _readImageInfo = readImageInfo ?? _imageInfoFromCanvas,
       memory = memory ?? PictureMemory() {
    this.memory.join(this, onWarning: _warn);
  }

  final bool round;
  final PictureMemory memory;

  @override
  int get bytes =>
      _layers.fold(0, (sum, layer) => sum + layer.bytes) +
      _pagePreviews.values.fold(0, (sum, preview) => sum + preview.image.width * preview.image.height * 4);

  @override
  int get shownBytes =>
      _layers.where((layer) => layer.used == _paints).fold(0, (sum, layer) => sum + layer.bytes) +
      _pagePreviews.values.where((preview) => preview.used == _paints)
          .fold(0, (sum, preview) => sum + preview.image.width * preview.image.height * 4);

  @override
  void letGo(Kept rank, int bytes) {
    if (rank == Kept.near) return;
    _layers.removeWhere((layer) {
      if (bytes <= 0 || (layer.used == _paints) != (rank == Kept.shown)) return false;
      bytes -= layer.bytes;
      layer.image.dispose();
      return true;
    });
    _pagePreviews.removeWhere((_, preview) {
      if (bytes <= 0 || (preview.used == _paints) != (rank == Kept.shown)) return false;
      bytes -= preview.image.width * preview.image.height * 4;
      preview.image.dispose();
      return true;
    });
  }

  static const _most = 10000;

  static TextEmbed? _fromCanvas(int id) => textEmbed(id: id);
  static TypedPageOut? _pageFromCanvas(int id) => typedPage(id: id);
  static PageImageInfo _imageInfoFromCanvas(int id) {
    final info = imageAssetInfo(assetId: id);
    return info == null ? null : (info.$1, info.$2);
  }

  final TextEmbed? Function(int id) _read;
  final TypedPageOut? Function(int id) _readPage;
  final PageImageInfo Function(int id) _readImageInfo;
  final Iterable<EmbedFrame>? Function()? _visible;
  final _kept = <int, ({int stamp, double width, TextBoxLayout layout})>{};
  final _keptPages = <int, ({int stamp, double width, int ink, int paper, int sheet, int line, int subtle, TypedPageLayout layout})>{};
  final _pagePreviews = <int, ({int stamp, int ink, int paper, int sheet, int line, String title, int source, int used, Image image})>{};
  final _pageImageIds = VelloImageIds();
  final _layers = <_TextLayer>[];
  int _paints = 0;

  @visibleForTesting
  int get debugKeptTextCount => _kept.length;

  @visibleForTesting
  int get debugKeptPageCount => _keptPages.length;

  int? typed;
  final _source = <int>{};

  bool showsMarkdown(int id) => _source.contains(id);

  void toggleMarkdown(int id) {
    if (!_source.add(id)) _source.remove(id);
    _kept.remove(id)?.layout.dispose();
    _keptPages.remove(id)?.layout.dispose();
    _pagePreviews.remove(id)?.image.dispose();
    _layers.removeWhere((layer) {
      if (!layer.drawn.containsKey(id)) return false;
      layer.image.dispose();
      return true;
    });
  }

  bool get sharp => _layers.every((layer) => layer.sharp);

  void _warn() {
    if (_kept.isEmpty && _keptPages.isEmpty) return;
    if (memory.hidden) return _releaseLayouts();
    final visible = _visible?.call();
    if (visible == null) return _releaseLayouts();
    final keepTexts = <int>{};
    final keepPages = <int>{};
    for (final frame in visible) {
      if (frame.text) {
        keepTexts.add(frame.id);
      } else if (frame.page) {
        keepPages.add(frame.id);
      }
    }
    _releaseLayouts(keepTexts: keepTexts, keepPages: keepPages);
  }

  void _releaseLayouts({Set<int> keepTexts = const {}, Set<int> keepPages = const {}}) {
    _kept.removeWhere((id, kept) {
      if (id == typed || keepTexts.contains(id)) return false;
      kept.layout.dispose();
      return true;
    });
    _keptPages.removeWhere((id, kept) {
      if (id == typed || keepPages.contains(id)) return false;
      kept.layout.dispose();
      return true;
    });
  }

  TypedPageLayout? pageOf(
    EmbedFrame frame, {
    required Color ink,
    required Color paper,
    Color? sheetColor,
    Color? lineColor,
    Color? subtleInk,
  }) {
    final resolvedSheet = sheetColor ?? paper;
    final resolvedLine = lineColor ?? ink.withValues(alpha: 0.25);
    final resolvedSubtle = subtleInk ?? ink.withValues(alpha: 0.55);
    final (inkArgb, paperArgb, sheetArgb, lineArgb, subtleArgb) = (
      ink.toARGB32(),
      paper.toARGB32(),
      resolvedSheet.toARGB32(),
      resolvedLine.toARGB32(),
      resolvedSubtle.toARGB32(),
    );
    final kept = _keptPages[frame.id];
    if (kept != null &&
        kept.stamp == frame.textStamp &&
        kept.width == frame.pageWidth &&
        kept.ink == inkArgb &&
        kept.paper == paperArgb &&
        kept.sheet == sheetArgb &&
        kept.line == lineArgb &&
        kept.subtle == subtleArgb) {
      return kept.layout;
    }
    final content = _readPage(frame.id);
    if (content == null) return null;
    if (kept != null) {
      kept.layout.update(
        content.text,
        width: frame.pageWidth,
        ink: ink,
        paper: paper,
        sheetColor: resolvedSheet,
        lineColor: resolvedLine,
        subtleInk: resolvedSubtle,
        paperWidthMm: content.paperWidthMm,
        paperHeightMm: content.paperHeightMm,
        showMarkdown: showsMarkdown(frame.id),
        imageInfo: _readImageInfo,
      );
      _keptPages[frame.id] = (
        stamp: frame.textStamp,
        width: frame.pageWidth,
        ink: inkArgb,
        paper: paperArgb,
        sheet: sheetArgb,
        line: lineArgb,
        subtle: subtleArgb,
        layout: kept.layout,
      );
      return kept.layout;
    }
    if (_keptPages.length >= _most) {
      final drop = _keptPages.keys.where((id) => id != typed).firstOrNull;
      if (drop != null) _keptPages.remove(drop)!.layout.dispose();
    }
    final layout = TypedPageLayout.fromPage(
      content,
      frame.pageWidth,
      ink: ink,
      paper: paper,
      sheetColor: resolvedSheet,
      lineColor: resolvedLine,
      subtleInk: resolvedSubtle,
      showMarkdown: showsMarkdown(frame.id),
      imageInfo: _readImageInfo,
    );
    _keptPages[frame.id] = (
      stamp: frame.textStamp,
      width: frame.pageWidth,
      ink: inkArgb,
      paper: paperArgb,
      sheet: sheetArgb,
      line: lineArgb,
      subtle: subtleArgb,
      layout: layout,
    );
    return layout;
  }

  static Rect _seenOnPage(EmbedFrame frame, Size viewport) {
    final at = frame.pictureRect;
    final scale = frame.textScale;
    return Rect.fromLTWH(-at.left / scale, -at.top / scale, viewport.width / scale, viewport.height / scale);
  }

  String pageImageKey(TypedPageLayout layout, EmbedFrame frame, Size viewport,
      Image? Function(int assetId, double side) imageOf, {required bool farPreview}) {
    if (layout.images.isEmpty) return '';
    if (farPreview) return ' ${_previewSource(layout, imageOf)}';
    final seen = _seenOnPage(frame, viewport);
    final images = StringBuffer();
    for (final slice in layout.images) {
      final id = slice.assetId;
      if (id == null || slice.missing || !slice.rect.overlaps(seen)) continue;
      final image = imageOf(id, slice.rect.longestSide);
      images.write(' $id:${image == null ? 0 : _pageImageIds.idOf(image)}');
    }
    return images.toString();
  }

  int _previewSource(TypedPageLayout layout, Image? Function(int assetId, double side)? imageOf) {
    final first = layout.images.where((image) => image.sheet == 0).firstOrNull;
    if (first == null || first.missing || first.assetId == null) return 0;
    final image = imageOf?.call(first.assetId!, layout.sheets.firstOrNull?.width ?? layout.box.width);
    return image == null ? 0 : _pageImageIds.idOf(image);
  }

  Image? _farPreviewOf(
    EmbedFrame frame,
    TypedPageLayout layout, {
    required Color ink,
    required Color paper,
    required Color sheetColor,
    required Color lineColor,
    Image? Function(int assetId, double side)? imageOf,
  }) {
    final (inkArgb, paperArgb, sheetArgb, lineArgb) = (
      ink.toARGB32(),
      paper.toARGB32(),
      sheetColor.toARGB32(),
      lineColor.toARGB32(),
    );
    final first = layout.sheets.isEmpty ? (Offset.zero & layout.box) : layout.sheets.first;
    final source = _previewSource(layout, imageOf);
    final old = _pagePreviews[frame.id];
    if (old != null &&
        old.stamp == frame.textStamp &&
        old.ink == inkArgb &&
        old.paper == paperArgb &&
        old.sheet == sheetArgb &&
        old.line == lineArgb &&
        old.title == frame.name &&
        old.source == source) {
      _pagePreviews[frame.id] = (
        stamp: old.stamp,
        ink: old.ink,
        paper: old.paper,
        sheet: old.sheet,
        line: old.line,
        title: old.title,
        source: source,
        used: _paints,
        image: old.image,
      );
      return old.image;
    }
    final scale = math.min(1.0, _previewMaxSide / math.max(1.0, first.longestSide));
    final width = math.max(1, (first.width * scale).round());
    final height = math.max(1, (first.height * scale).round());
    if (!memory.room(width * height * 4, Kept.shown)) return null;
    final recorder = PictureRecorder();
    layout.paint(
      Canvas(recorder),
      imageOf: imageOf,
      farPreview: true,
      title: frame.name,
      previewSize: Size(width.toDouble(), height.toDouble()),
    );
    final image = _imageOf(recorder, width, height);
    _pagePreviews.remove(frame.id)?.image.dispose();
    _pagePreviews[frame.id] = (
      stamp: frame.textStamp,
      ink: inkArgb,
      paper: paperArgb,
      sheet: sheetArgb,
      line: lineArgb,
      title: frame.name,
      source: source,
      used: _paints,
      image: image,
    );
    return image;
  }

  void paintPage(
    Canvas canvas,
    EmbedFrame frame,
    Size viewport, {
    required Color ink,
    required Color paper,
    Color? sheetColor,
    Color? lineColor,
    Color? subtleInk,
    Image? Function(int assetId, double side)? imageOf,
    bool farPreview = false,
  }) {
    final resolvedSheet = sheetColor ?? paper;
    final resolvedLine = lineColor ?? ink.withValues(alpha: 0.25);
    final resolvedSubtle = subtleInk ?? ink.withValues(alpha: 0.55);
    final layout = pageOf(
      frame,
      ink: ink,
      paper: paper,
      sheetColor: resolvedSheet,
      lineColor: resolvedLine,
      subtleInk: resolvedSubtle,
    );
    if (layout == null) return;
    final at = frame.pictureRect;
    final scale = frame.textScale;
    if (farPreview) {
      final preview = _farPreviewOf(
        frame,
        layout,
        ink: ink,
        paper: paper,
        sheetColor: resolvedSheet,
        lineColor: resolvedLine,
        imageOf: imageOf,
      );
      if (preview != null) {
        canvas.drawImageRect(
          preview,
          Rect.fromLTWH(0, 0, preview.width.toDouble(), preview.height.toDouble()),
          at,
          Paint()..filterQuality = FilterQuality.medium,
        );
        return;
      }
      canvas
        ..save()
        ..translate(at.left, at.top);
      layout.paint(canvas, imageOf: imageOf, farPreview: true, title: frame.name, previewSize: at.size);
      canvas.restore();
      return;
    }
    canvas
      ..save()
      ..translate(at.left, at.top)
      ..scale(scale);
    layout.paint(
      canvas,
      seen: _seenOnPage(frame, viewport),
      imageOf: imageOf,
    );
    canvas.restore();
  }

  Image pagePicture(
    EmbedFrame frame,
    Size viewport,
    int width,
    int height, {
    Rect? area,
    required Color ink,
    required Color paper,
    Color? sheetColor,
    Color? lineColor,
    Color? subtleInk,
    Image? Function(int assetId, double side)? imageOf,
    bool farPreview = false,
  }) {
    final recorder = PictureRecorder();
    final canvas = Canvas(recorder);
    if (area != null) canvas.translate(-area.left, -area.top);
    paintPage(
      canvas..scale(width / viewport.width, height / viewport.height),
      frame,
      viewport,
      ink: ink,
      paper: paper,
      sheetColor: sheetColor,
      lineColor: lineColor,
      subtleInk: subtleInk,
      imageOf: imageOf,
      farPreview: farPreview,
    );
    return _imageOf(recorder, area?.width.toInt() ?? width, area?.height.toInt() ?? height);
  }

  TextBoxLayout? of(EmbedFrame frame) {
    final kept = _kept[frame.id];
    if (kept != null && kept.stamp == frame.textStamp && kept.width == frame.pageWidth) return kept.layout;
    final content = _read(frame.id);
    if (content == null) return null;
    _kept.remove(frame.id)?.layout.dispose();
    if (_kept.length >= _most) {
      final drop = _kept.keys.where((id) => id != typed).firstOrNull;
      if (drop != null) _kept.remove(drop)!.layout.dispose();
    }
    final layout = TextBoxLayout.fromEmbed(content, frame.pageWidth, showMarkdown: showsMarkdown(frame.id));
    _kept[frame.id] = (stamp: frame.textStamp, width: frame.pageWidth, layout: layout);
    return layout;
  }

  void paint(Canvas canvas, List<EmbedFrame> frames, Size viewport, double ratio) {
    _paints++;
    _layers.removeWhere((layer) {
      if (_paints - layer.used <= _paintsKept) return false;
      layer.image.dispose();
      return true;
    });
    if (_few(frames)) return _draw(canvas, frames, viewport);
    var layer = _layers.where((layer) => frames.any((frame) => layer.drawn.containsKey(frame.id))).firstOrNull;
    var move = layer?.moveTo(frames, viewport, ratio);
    var others = move == null ? frames : [for (final frame in frames) if (!layer!.drawn.containsKey(frame.id)) frame];
    if (move == null || !_few(others)) {
      final area = _areaOf(frames, viewport, ratio);
      final apart = _few(frames.where((frame) => frame.selected));
      bool fits(EmbedFrame frame) => !(apart && frame.selected) && area.expandToInclude(frame.pictureRect) == area;
      if (move == null || !_few(others.where(fits))) {
        _layers.remove(layer);
        layer?.image.dispose();
        final fine = math.min(ratio, _longestSide / area.longestSide);
        final width = (area.width * fine).round(), height = (area.height * fine).round();
        if (!memory.room(width * height * 4, Kept.shown)) return _draw(canvas, frames, viewport);
        _layers.add(layer = _layerOf(frames.where(fits).toList(), area, fine, width, height));
        move = (scale: 1, shift: Offset.zero);
        others = [for (final frame in frames) if (!layer.drawn.containsKey(frame.id)) frame];
      }
    }
    layer!.used = _paints;
    canvas.drawImageRect(layer.image, Offset.zero & layer.size, (layer.area.topLeft * move.scale + move.shift) & (layer.area.size * move.scale),
        Paint()..filterQuality = FilterQuality.low);
    _draw(canvas, others, viewport);
  }

  Rect pictureBounds(List<EmbedFrame> frames) {
    Rect bounds(EmbedFrame frame) {
      final rect = frame.pictureRect;
      final layout = of(frame);
      if (layout == null) return rect;
      final scale = frame.textScale;
      return rect.expandToInclude(rect.topLeft & (layout.box * scale)).inflate(layout.size * scale);
    }
    return frames.map(bounds).reduce((a, b) => a.expandToInclude(b));
  }

  Image picture(List<EmbedFrame> frames, Size viewport, int width, int height, {Rect? area}) {
    final recorder = PictureRecorder();
    final canvas = Canvas(recorder);
    if (area != null) canvas.translate(-area.left, -area.top);
    _draw(canvas..scale(width / viewport.width, height / viewport.height), frames, viewport);
    return _imageOf(recorder, area?.width.toInt() ?? width, area?.height.toInt() ?? height);
  }

  bool _few(Iterable<EmbedFrame> frames) {
    var blocks = 0;
    return frames.every((frame) => (blocks += of(frame)?.blocks.length ?? 0) <= _mostDrawnDirectly);
  }

  void _draw(Canvas canvas, Iterable<EmbedFrame> frames, Size seen, [Offset from = Offset.zero]) {
    for (final frame in frames) {
      if (of(frame) case final layout?) {
        final clip = round && layout.background != null;
        if (clip) {
          canvas
            ..save()
            ..clipRRect(frame.card.shift(-from));
        }
        paintTextBox(canvas, layout, frame.pictureRect.shift(-from), frame.textScale, viewport: seen);
        if (clip) canvas.restore();
      }
    }
  }

  static Rect _areaOf(List<EmbedFrame> frames, Size viewport, double ratio) {
    final near = Rect.fromLTRB(-viewport.width / 4, -viewport.height / 4, viewport.width * 1.25, viewport.height * 1.25);
    final all = frames.map((frame) => frame.pictureRect).reduce((all, rect) => all.expandToInclude(rect)).intersect(near);
    return Rect.fromLTRB((all.left * ratio).floor() / ratio, (all.top * ratio).floor() / ratio,
        (all.right * ratio).ceil() / ratio, (all.bottom * ratio).ceil() / ratio);
  }

  _TextLayer _layerOf(List<EmbedFrame> frames, Rect area, double fine, int width, int height) {
    final recorder = PictureRecorder();
    _draw(Canvas(recorder)..scale(fine), frames, area.size, area.topLeft);
    final image = _imageOf(recorder, width, height);
    return _TextLayer(image, area, {for (final frame in frames) frame.id: frame});
  }

  static Image _imageOf(PictureRecorder recorder, int width, int height) {
    final picture = recorder.endRecording();
    final image = picture.toImageSync(width, height);
    picture.dispose();
    return image;
  }

  void relieve() {
    for (final layer in _layers) {
      layer.image.dispose();
    }
    _layers.clear();
    for (final preview in _pagePreviews.values) {
      preview.image.dispose();
    }
    _pagePreviews.clear();
    _releaseLayouts();
  }

  void dispose() {
    memory.leave(this);
    relieve();
    for (final kept in _kept.values) {
      kept.layout.dispose();
    }
    _kept.clear();
    for (final kept in _keptPages.values) {
      kept.layout.dispose();
    }
    _keptPages.clear();
  }
}

typedef _Move = ({double scale, Offset shift});

class _TextLayer {
  int get bytes => image.width * image.height * 4;
  _TextLayer(this.image, this.area, this.drawn);

  final Image image;
  final Rect area;
  final Map<int, EmbedFrame> drawn;
  int used = 0;
  bool sharp = true;
  int _still = 0;
  _Move? _last;

  Size get size => Size(image.width.toDouble(), image.height.toDouble());

  _Move? moveTo(List<EmbedFrame> frames, Size viewport, double ratio) {
    final first = frames.firstWhere((frame) => drawn.containsKey(frame.id));
    final (from, to) = (drawn[first.id]!.pictureRect, first.pictureRect);
    final scale = to.width / from.width;
    final move = (scale: scale, shift: to.topLeft - from.topLeft * scale);
    if (scale < 0.7 || scale > 1.4) return null;
    final seen = (Offset.zero & viewport).deflate(1);
    var found = 0;
    bool moved(double was, double now, double shift) => (was * scale + shift - now).abs() > 0.1;
    bool visible(Float64List rect) => math.max(rect[2], rect[3]) * scale > 1.01 &&
        seen.overlaps(Rect.fromLTWH(rect[0] * scale + move.shift.dx, rect[1] * scale + move.shift.dy, rect[2] * scale, rect[3] * scale));
    for (final frame in frames) {
      final old = drawn[frame.id];
      if (old == null) continue;
      final (was, now) = (old.rect, frame.rect);
      if (old.textStamp != frame.textStamp || old.pageWidth != frame.pageWidth || old.selected != frame.selected ||
          moved(was[0], now[0], move.shift.dx) || moved(was[1], now[1], move.shift.dy) ||
          moved(was[2], now[2], 0) || moved(was[3], now[3], 0)) {
        return null;
      }
      found++;
    }
    if (found != drawn.length) {
      final ids = {for (final frame in frames) frame.id};
      if (drawn.values.any((frame) => !ids.contains(frame.id) && visible(frame.rect))) return null;
    }
    _still = move == _last ? _still + 1 : 0;
    _last = move;
    double off(double pixels) => (pixels - pixels.roundToDouble()).abs();
    sharp = (scale - 1).abs() * area.longestSide * ratio < 0.05 &&
        off(move.shift.dx * ratio) < 0.05 && off(move.shift.dy * ratio) < 0.05;
    return _still >= _paintsUntilSharp && !sharp ? null : move;
  }
}
