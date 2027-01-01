import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show Listenable, mapEquals;
import 'package:flutter/material.dart' show IconData, Icons;
import 'package:flutter/painting.dart';

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show EmbedFrame, EmbedKind, EmbedListItem, FloatingEmbedOut, FrameOut, MindMapOut;
import '../../theme/brand.dart';
import 'frame_owner.dart';
import 'picture_memory.dart';
import 'mind_map.dart';
import 'pinned_card.dart' show PinnedCard, PinnedInFrame, fitsVisualViewport, paintVisualFrame;
import 'vello_scheduler.dart';

extension PinnedPicture on EmbedFrame {
  bool get pdf => kind == EmbedKind.pdf;
  int get picture => pdf ? ~id : assetId;
}

extension EmbedKindName on EmbedKind {
  String get noun => switch (this) {
    EmbedKind.mindMap => 'mind map',
    EmbedKind.image => 'image',
    EmbedKind.pdf => 'PDF',
    EmbedKind.web => 'website',
    EmbedKind.visual => 'visual',
    EmbedKind.text => 'text box',
    EmbedKind.page => 'page',
    EmbedKind.sound => 'audio recorder',
  };

  IconData get icon => switch (this) {
    EmbedKind.mindMap => Icons.account_tree_outlined,
    EmbedKind.image => Icons.image_outlined,
    EmbedKind.pdf => Icons.picture_as_pdf_outlined,
    EmbedKind.web => Icons.language,
    EmbedKind.visual => Icons.code,
    EmbedKind.text => Icons.title,
    EmbedKind.page => Icons.article_outlined,
    EmbedKind.sound => Icons.mic_none,
  };

  bool get windowed => this == EmbedKind.pdf || this == EmbedKind.web || this == EmbedKind.visual || this == EmbedKind.page;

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

class EmbedImages implements PictureHolder, Listenable {
  EmbedImages(this._read, {this.frames, PictureMemory? memory}) : memory = memory ?? PictureMemory() {
    this.memory.join(this, onResume: _startWaiting, onWarning: _onWarning);
  }

  static const _largest = 4096;
  static const _smallest = 256;
  static const _still = Duration(milliseconds: 300);

  BrandTokens theme = BrandTokens.light;

  ui.Color get damagedSurface => theme == BrandTokens.light ? theme.sheetPlain : theme.surface;

  final FrameOwner? frames;
  final PictureMemory memory;
  final Uint8List? Function(int) _read;
  final _images = <(int, int), ui.Image>{};
  final _pending = <int, int>{};
  final _failed = <int>{};
  final _stored = <int, int>{};
  final _least = <int, int>{};
  int _bytes = 0;
  int _making = 0;
  int _pressure = 0;
  int _inspectedKeys = 0;
  int get debugInspectedKeys => _inspectedKeys;

  void _onWarning() => _pressure++;
  late final _work = VelloScheduler<int>(frames?.work ?? WorkOrder(), _fill, maxActive: 1);
  Map<int, ui.Size>? _inView;
  int _cap = _largest;
  int? _limit;
  Timer? _rise;
  int? _shrinking;
  Set<int> _listed = const {};
  bool _disposed = false;
  final _drawnAgain = <int>{};
  final _outdated = <int>{};
  void Function()? onChanged;
  Future<ui.Image?> Function(int id, int side)? drawPdf;
  bool Function(ui.Canvas canvas, int id, ui.Rect rect)? paintPdfOverflow;
  void Function(ui.Canvas canvas, int id, ui.Rect rect, ui.Size viewport, double ratio)? paintColumn;

  MindMapOut? Function(int id, BigInt revision)? readMindMap;
  final _maps = <(int, BigInt), MindMapOut>{};
  final _shownMaps = Expando<MindMapOut>();
  final _drawings = <(int, BigInt), ({ui.Picture picture, Map<int, ui.Image> photos, HighlighterOverlap overlap})>{};
  int _drawingBytes = 0;
  final _mapSizes = <int, ui.Size>{};

  MindMapOut? mapOf(EmbedFrame card) {
    final revision = card.mapRevision;
    return revision == null ? null : _shownMaps[card] ?? _maps[(card.id, revision)];
  }

  void copyMapsFrom(EmbedImages source) => _maps.addAll(source._maps);

  bool prepareMaps(FrameOut frame, FrameOut? visible, {double pixelRatio = 1}) {
    if (_maps.isEmpty && frame.pinnedEmbeds.isEmpty && frame.pages.every((page) => page.pinnedEmbeds.isEmpty)) return true;
    final keep = <(int, BigInt)>{};
    final revision = frame.assistantRevision;
    _mapSizes.clear();
    var ready = true;
    for (final source in [frame, ?visible]) {
      for (final card in source.pinned) {
        if (!card.mindMap) continue;
        final stamp = card.mapRevision;
        final current = identical(source, frame);
        if (stamp == null) {
          if (current) ready = false;
          continue;
        }
        final key = (card.id, stamp);
        final map = mapOf(card) ?? (current && revision != null ? readMindMap?.call(card.id, revision) : null);
        if (map == null) {
          if (current) ready = false;
          continue;
        }
        keep.add(key);
        _maps[key] = map;
        _shownMaps[card] = map;
        final ratio = card.pageZoom * pixelRatio;
        for (final photo in mapPhotos(map)) {
          final size = mapRect(photo.rect).size * ratio;
          if (size.longestSide > (_mapSizes[photo.assetId]?.longestSide ?? 0)) _mapSizes[photo.assetId] = size;
        }
      }
    }
    _maps.removeWhere((key, _) => !keep.contains(key));
    for (final key in _drawings.keys.where((key) => !keep.contains(key)).toList()) {
      _dropDrawing(key);
    }
    return ready;
  }

  void _dropDrawing((int, BigInt) key) {
    final drawing = _drawings.remove(key)!;
    _drawingBytes -= drawing.picture.approximateBytesUsed;
    drawing.picture.dispose();
  }

  void paintMap(ui.Canvas canvas, EmbedFrame card, double pixelRatio, HighlighterOverlap overlap) {
    final map = mapOf(card);
    if (map == null) throw StateError('Missing displayed mind map');
    final key = (card.id, card.mapRevision!);
    final scale = card.pictureRect.width / map.bounds.$3;
    if (!scale.isFinite || scale <= 0) return;
    final photos = <int, ui.Image>{};
    for (final photo in mapPhotos(map)) {
      final side = mapRect(photo.rect).longestSide * scale;
      final image = lookup(photo.assetId, side, pixelRatio);
      final prior = photos[photo.assetId];
      if (image != null && (prior == null || image.width > prior.width || image.height > prior.height)) {
        photos[photo.assetId] = image;
      }
    }
    var held = _drawings[key];
    if (held != null && (held.overlap != overlap || !mapEquals(held.photos, photos))) {
      _dropDrawing(key);
      held = null;
    }
    final area = ui.Offset.zero & mapRect(map.bounds).size;
    final ui.Picture picture;
    if (held == null) {
      final recorder = ui.PictureRecorder();
      paintMindMap(ui.Canvas(recorder, area), area, map, overlap: overlap, image: (id, _) => photos[id]);
      picture = recorder.endRecording();
    } else {
      picture = held.picture;
    }
    canvas
      ..save()
      ..translate(card.pictureRect.left, card.pictureRect.top)
      ..scale(scale)
      ..drawPicture(picture)
      ..restore();
    if (held != null) return;
    final size = picture.approximateBytesUsed;
    if (!memory.hidden && memory.used + size <= memory.limit && _maps.containsKey(key)) {
      _drawings[key] = (picture: picture, photos: photos, overlap: overlap);
      _drawingBytes += size;
    } else {
      picture.dispose();
    }
  }

  final _listeners = <void Function()>[];

  void pdfPageChanged() => _tell(FrameReason.pdfPage);

  @override
  void addListener(void Function() listener) => _listeners.add(listener);

  @override
  void removeListener(void Function() listener) => _listeners.remove(listener);

  bool failed(int id) => _failed.contains(id);

  bool has(int id) => !_outdated.contains(id) && _held(id).isNotEmpty;

  List<(int, int)> _held(int id) => _images.keys.where((key) => key.$1 == id).toList();

  void forgetPdf(int id, {bool discard = false}) {
    final picture = ~id;
    _failed.remove(picture);
    if (_work.isRunning(picture)) _drawnAgain.add(picture);
    if (discard) {
      _held(picture).forEach(_drop);
      _outdated.remove(picture);
    } else if (_held(picture).isNotEmpty) {
      _outdated.add(picture);
    }
    _announce(picture);
  }

  void _drop((int, int) key) {
    final image = _images.remove(key)!;
    for (final entry in _drawings.entries.toList()) {
      if (identical(entry.value.photos[key.$1], image)) _dropDrawing(entry.key);
    }
    _bytes -= image.width * image.height * 4;
    image.dispose();
  }

  void follow(Map<int, ui.Size> inView, {Set<int> listed = const {}}) {
    if (_mapSizes.isNotEmpty) {
      inView = {...inView};
      for (final MapEntry(:key, :value) in _mapSizes.entries) {
        if (value.longestSide > (inView[key]?.longestSide ?? 0)) inView[key] = value;
      }
    }
    _listed = listed;
    if (!mapEquals(inView, _inView) || memory.photoLimit != _limit) {
      _inView = inView;
      _limit = memory.photoLimit;
      _fit();
    }
    if (_making == 0 && memory.used > memory.limit) _shrinkOne();
    if (_shrinking != null && !_tooLarge(_shrinking!)) _shrinking = null;
    _startWaiting();
  }

  bool _isInView(int id) => _inView?.containsKey(id) ?? true;

  void _startWaiting() => _work.want(
    [?_shrinking, ..._pending.keys.where(_isInView)],
    later: _pending.keys.where(_listed.contains),
  );

  void _fit() {
    _rise?.cancel();
    final cap = _capOfView();
    if (cap <= _cap) {
      _cap = cap;
    } else {
      _rise = Timer(_still, () {
        _cap = _capOfView();
        memory.photoNeed = _bytesInView(_cap);
        _tell(FrameReason.image);
      });
    }
    memory.photoNeed = _bytesInView(_cap);
  }

  int _capOfView() {
    var cap = _largest;
    while (cap > _smallest && _bytesInView(cap) > memory.photoLimit) {
      cap ~/= 2;
    }
    return cap;
  }

  int _bytesInView(int cap) => (_inView ?? const {}).keys
      .where((id) => !failed(id))
      .fold(0, (sum, id) => sum + _bytesOf(id, _need(id, cap)));

  int _need(int id, int cap) =>
      math.max(math.min(_side(_inView![id]!.longestSide, _stored[id] ?? _largest), cap), _least[id] ?? 0);

  int _bytesOf(int id, int side) {
    final shown = _inView?[id] ?? const ui.Size.square(1);
    return shown.isEmpty ? 0 : (side * side * 4 * shown.shortestSide / shown.longestSide).ceil();
  }

  static int _side(double pixels, int limit) {
    var side = 1;
    while (side < pixels && side < limit) {
      side *= 2;
    }
    return math.min(side, limit);
  }

  int _capOf(int id) => _inView != null && _isInView(id) ? _cap : _largest;

  int _best(int id, int target) {
    if (_images.isEmpty) return 0;
    if (target > 0) {
      _inspectedKeys++;
      if (_images.containsKey((id, target))) return target;
    }
    var best = 0;
    for (final (asset, size) in _images.keys) {
      _inspectedKeys++;
      if (asset != id) continue;
      if (best < target ? size > best : size >= target && size < best) {
        best = size;
      }
    }
    return best;
  }

  bool _tooLarge(int id) {
    if (_inView == null || !_isInView(id) || failed(id)) return false;
    final need = _need(id, _cap);
    return _best(id, need) > need;
  }

  Kept _rankOf(int id) => _inView?.containsKey(id) ?? false
      ? Kept.shown
      : _inView != null && _listed.contains(id)
      ? Kept.near
      : Kept.spare;

  @override
  int get bytes => _bytes + _making + _drawingBytes;

  @override
  void letGo(Kept rank, int bytes) {
    _pressure++;
    final target = this.bytes - bytes;
    for (final key in _drawings.keys.toList()) {
      if (this.bytes <= target) return;
      _dropDrawing(key);
    }
    final most = target - _making;
    for (final (id, size) in _images.keys.toList()) {
      if (_bytes <= most) return;
      final kept = switch (_rankOf(id)) {
        Kept.shown when size != _best(id, _need(id, _cap)) => Kept.spare,
        Kept.near when size != _best(id, 1) => Kept.spare,
        final kept => kept,
      };
      if (kept == rank) _drop((id, size));
    }
  }

  bool _shrinkOne() {
    final other = _inView?.keys.where(_tooLarge).firstOrNull;
    if (other == null) return false;
    _shrinking = other;
    _pending[other] = _need(other, _cap);
    return true;
  }

  bool _makeRoom(int id, int bytes) {
    final rank = _rankOf(id);
    if (memory.room(bytes, rank) || _inView == null) return true;
    if (rank != Kept.shown) return false;
    if (_tooLarge(id)) return true;
    if (_shrinkOne()) {
      _startWaiting();
      return false;
    }
    return _bytesInView(_cap) <= memory.photoLimit;
  }

  void _announce(int id) => _tell(id < 0 ? FrameReason.pdfPage : FrameReason.image);

  void _tell(FrameReason reason) {
    frames?.changed(reason);
    onChanged?.call();
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  ui.Image? lookup(int id, double side, double pixelRatio) {
    if (_disposed || memory.hidden || failed(id)) return null;
    final target = math.min(_side(side * pixelRatio, _stored[id] ?? _largest), _capOf(id));
    final best = _best(id, target);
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

  final _pageWidths = Expando<double>();

  void paintVisual(ui.Canvas canvas, ui.Rect rect, int id, {required bool damaged, required double pageWidth, required double pixelRatio}) {
    if (rect.isEmpty) return;
    if (damaged || id == 0 || failed(id)) {
      paint(canvas, rect, id, damaged: damaged, pixelRatio: pixelRatio);
      return;
    }
    final image = lookup(id, rect.longestSide, pixelRatio);
    if (image == null) return;
    final viewport = ui.Size(pageWidth, rect.height * pageWidth / rect.width);
    if (!fitsVisualViewport(image, viewport)) {
      paint(canvas, rect, id, damaged: damaged, pageWidth: pageWidth, pixelRatio: pixelRatio);
      return;
    }
    _pageWidths[image] = pageWidth;
    paintVisualFrame(canvas, image, rect);
  }

  void paint(
    ui.Canvas canvas,
    ui.Rect rect,
    int id, {
    required bool damaged,
    double? pageWidth,
    required double pixelRatio,
  }) {
    if (id == 0 && !damaged) {
      canvas.drawRect(rect, ui.Paint()..color = BrandTokens.light.sheetPlain);
      return;
    }
    if (damaged || failed(id)) {
      canvas.save();
      canvas.clipRect(rect);
      canvas.drawRect(rect, ui.Paint()..color = damagedSurface);
      final label = TextPainter(
        text: TextSpan(
          text: id < 0 ? "This PDF can't be shown" : "This image can't be shown",
          style: TextStyle(fontSize: 14, color: theme.ink),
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
    if (id < 0) canvas.drawRect(rect, ui.Paint()..color = theme.desk);
    final image = lookup(id, rect.longestSide, pixelRatio);
    if (image == null) return;
    final source = ui.Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    );
    final ink = ui.Paint()..filterQuality = ui.FilterQuality.low;
    if (pageWidth == null || ((_pageWidths[image] ?? pageWidth) - pageWidth).abs() < 1e-6 &&
        (source.height * rect.width - source.width * rect.height).abs() <= rect.longestSide) {
      if (pageWidth != null) _pageWidths[image] = pageWidth;
      canvas.drawImageRect(image, source, rect, ink);
      return;
    }
    final original = _pageWidths[image] ?? (id < 0 ? source.width : source.width * _stored[id]! / source.longestSide);
    final scale = original / source.width * rect.width / pageWidth;
    canvas
      ..save()
      ..clipRect(rect)
      ..drawImageRect(image, const ui.Rect.fromLTWH(0, 0, 1, 1), rect, ui.Paint())
      ..drawImageRect(image, source, rect.topLeft & (source.size * scale), ink)
      ..restore();
  }

  bool _keepDecoded(int id, int target, int size, int imageBytes, {required bool pressured, required bool tighter}) {
    if (_inView == null) return true;
    final inView = _isInView(id);
    final listed = _listed.contains(id);
    if (!inView && !listed && id != _shrinking) return false;
    if (inView) {
      final need = _need(id, _cap);
      if (target > need && size > need && (pressured || target > _capOf(id) || memory.used + imageBytes > memory.limit)) {
        return false;
      }
      if (!pressured && !tighter && size <= target && size >= need) return true;
      final best = _best(id, need);
      final shrinking = id == _shrinking || best > need;
      if (!_outdated.contains(id) && best >= need && size < best && !shrinking) return false;
      if (shrinking && size < best) return true;
      if (!pressured && !tighter && size <= target) return true;
      return _makeRoom(id, imageBytes);
    }
    if (!pressured && !tighter && size <= target) return true;
    return memory.room(imageBytes, Kept.near);
  }

  bool _retryAfterDiscard(int id, int target, int size) {
    if (_inView == null || !_isInView(id)) return false;
    final need = _need(id, _cap);
    final best = _best(id, need);
    if (target > need && size > need) {
      if (_outdated.contains(id) || best < need || (best > need && memory.used + _bytesOf(id, need) > memory.limit)) {
        _pending[id] = need;
        return true;
      }
      _pending.remove(id);
      return false;
    }
    if (!_outdated.contains(id) && best >= need && size < best && id != _shrinking && !_tooLarge(id)) {
      _pending.remove(id);
    }
    return false;
  }

  Future<void> _fill(int id) async {
    if (id == _shrinking) _shrinking = null;
    while (!memory.hidden && (_isInView(id) || _listed.contains(id) || id == _shrinking)) {
      if (_pending[id] == null) return;
      final target = math.min(_pending[id]!, _capOf(id));
      if (!_outdated.contains(id) && _images.containsKey((id, target))) {
        _pending.remove(id);
        return;
      }
      final bytes = _bytesOf(id, math.max(target, _least[id] ?? 0));
      if (!_makeRoom(id, bytes)) return;
      final usedBefore = memory.used;
      _making = bytes;
      final known = _stored.containsKey(id);
      final pressure = _pressure;
      ui.Image? image;
      try {
        image = id < 0 ? await _drawPdf(id, target) : await _decode(id, target);
      } catch (_) {
        _failed.add(id);
      }
      _making = 0;
      if (_disposed || memory.hidden) {
        image?.dispose();
        return;
      }
      final wanted = _pending[id];
      if (_drawnAgain.remove(id) || (_outdated.contains(id) && wanted != null && math.min(wanted, _capOf(id)) > target)) {
        image?.dispose();
        _failed.remove(id);
        continue;
      }
      if (image != null) {
        final size = math.max(image.width, image.height);
        final imageBytes = image.width * image.height * 4;
        if (size > target) _least[id] = size;
        if (!_outdated.contains(id) && _images.containsKey((id, size))) {
          image.dispose();
          final current = _pending[id];
          if (current == null || math.min(current, _capOf(id)) <= size || target >= _stored[id]!) {
            _pending.remove(id);
          }
          if (!known) _fit();
          _startWaiting();
          return;
        }
        final pressured = _pressure != pressure;
        final tighter = memory.used > usedBefore;
        if (!_keepDecoded(id, target, size, imageBytes, pressured: pressured, tighter: tighter)) {
          image.dispose();
          if (!known) _fit();
          if (_retryAfterDiscard(id, target, size)) continue;
          _startWaiting();
          return;
        }
        if (_outdated.remove(id)) _held(id).forEach(_drop);
        if (_images.containsKey((id, size))) _drop((id, size));
        _images[(id, size)] = image;
        _bytes += imageBytes;
        memory.room(0, _isInView(id) ? Kept.shown : _rankOf(id));
      }
      final current = _pending[id];
      if (failed(id) || current == null || math.min(current, _capOf(id)) <= target || target >= _stored[id]!) {
        _pending.remove(id);
      }
      if (!known) _fit();
      _startWaiting();
      _announce(id);
    }
  }

  Future<ui.Image?> _drawPdf(int id, int target) async {
    _stored[id] = _largest;
    final image = await drawPdf?.call(~id, target);
    if (image == null && !_disposed && !memory.hidden) _failed.add(id);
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
    _rise?.cancel();
    onChanged = null;
    _work.close();
    for (final key in _drawings.keys.toList()) {
      _dropDrawing(key);
    }
    _maps.clear();
    _mapSizes.clear();
    readMindMap = null;
    _listeners.clear();
    _pending.clear();
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    memory
      ..photoNeed = 0
      ..leave(this);
  }
}
