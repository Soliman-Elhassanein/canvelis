import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;

import '../../src/rust/api.dart' show FrameOut;
import 'frame_owner.dart';
import 'frame_presenter.dart' show CompositionPresentationPath, InkPresentationPath;
import 'picture_memory.dart';
import 'vello_compose.dart';
import 'vello_frame_queue.dart';

typedef ScreenBackdrop = ({ui.Picture picture, int bytes});

class ScreenUpload implements PictureHolder {
  ScreenUpload(this.compositor, {this.frames, PictureMemory? memory}) : memory = memory ?? PictureMemory() {
    this.memory.join(this, onResume: _resume);
  }

  final PictureMemory memory;
  final _uploaded = <int, int>{};
  final _displaced = <int>{};
  int _keptBytes = 0;
  int _making = 0;
  bool _retired = false;
  bool _lost = false;
  final _pageImages = <(String, ui.Rect), ({ui.Image image, ui.Rect target})>{};
  final _drawing = <(String, ui.Rect)>{};
  final _pageRefs = <int, int>{};
  int _pageBytes = 0;

  @override
  int get bytes => _keptBytes + _making + _pageBytes + imageBytes + (_backdrop?.bytes ?? 0);

  @override
  void letGo(Kept rank, int bytes) {
    final target = this.bytes - bytes;
    if (rank == Kept.shown) {
      _lost = _lost || _queue.pending || shownFrame != null;
      invalidate();
    }
    if (_keptBytes > 0) _dropIdle();
    if (_pageImages.isEmpty || this.bytes <= target) return;
    for (final key in _pageImages.keys.toList()) {
      if (this.bytes <= target) break;
      if (!_drawing.contains(key)) _dropPage(key);
    }
  }

  void _resume() {
    if (!_lost) return;
    _lost = false;
    frames?.changed(FrameReason.texture);
  }

  void drawPageImage(String key, VelloCanvas canvas, ui.Size viewport, ui.Image Function(ui.Rect) make,
      {ui.Rect Function()? bounds}) {
    if (canvas.refused != null) return;
    final screen = ui.Rect.fromLTWH(0, 0, canvas.width.toDouble(), canvas.height.toDouble());
    final sx = viewport.width / canvas.width, sy = viewport.height / canvas.height;
    var area = screen;
    if (bounds != null) {
      final visible = bounds().intersect(ui.Offset.zero & viewport);
      if (visible.isEmpty) return;
      final pixels = viewport * canvas.pixelRatio;
      area = ui.Rect.fromLTRB(
        pixels.width == canvas.width ? (visible.left / sx).floorToDouble() : 0,
        pixels.height == canvas.height ? (visible.top / sy).floorToDouble() : 0,
        (visible.right / sx).ceilToDouble(),
        (visible.bottom / sy).ceilToDouble(),
      ).intersect(screen);
    }
    final raster = (key, area);
    var cached = _pageImages.remove(raster);
    if (cached == null) {
      final size = area.width.toInt() * area.height.toInt() * 4;
      if (!memory.room(size, Kept.spare)) {
        letGo(Kept.spare, memory.used + size - memory.limit);
        if (!memory.room(size, Kept.spare)) {
          canvas.refused = 'page image budget';
          return;
        }
      }
      _pageBytes += size;
      final ui.Image image;
      try {
        image = make(area);
      } catch (_) {
        _pageBytes -= size;
        rethrow;
      }
      _pageRefs[ids.idOf(image)] = 1;
      cached = (image: image, target: ui.Rect.fromLTWH(area.left * sx, area.top * sy, area.width * sx, area.height * sy));
    }
    _drawing.add(raster);
    _pageImages[raster] = cached;
    final image = cached.image;
    canvas.drawImageRect(image, ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()), cached.target, ui.Paint());
  }

  void trimPageImages({int keep = 4}) {
    _drawing.clear();
    while (_pageImages.length > keep) {
      _dropPage(_pageImages.keys.first);
    }
  }

  void _dropPage((String, ui.Rect) key) {
    final image = _pageImages.remove(key)!.image;
    _releasePage(ids.idOf(image), image);
    image.dispose();
  }

  void _releasePage(int id, ui.Image image) {
    final refs = _pageRefs[id];
    if (refs == null) return;
    if (refs > 1) {
      _pageRefs[id] = refs - 1;
    } else {
      _pageRefs.remove(id);
      _pageBytes -= image.width * image.height * 4;
    }
  }

  void _dropIdle() {
    if (_making == 0) {
      _dropImages();
      return;
    }
    for (final id in _displaced) {
      compositor.drop(id);
      _uploaded.remove(id);
    }
    _displaced.clear();
    _keptBytes = 0;
  }

  void _dropImages() {
    _making = 0;
    _uploaded.keys.forEach(compositor.drop);
    _displaced.clear();
    _uploaded.clear();
    _keptBytes = 0;
  }

  final VelloCompositor compositor;
  final FrameOwner? frames;
  final ids = VelloImageIds();
  late final _queue = VelloFrameQueue<ScreenUploadRequest, Composed>(
    _render,
    publish: _publish,
    releaseRequest: (request) {
      request.images.forEach(_releasePage);
      request.dispose();
    },
    releaseResult: (result) {
      _dropImages();
      result.image.dispose();
    },
    equivalent: (a, b) => a.same(b),
    failed: _markFailed,
  );
  ScreenUploadRequest? _shown;
  Composed? _pixels;
  ScreenUploadRequest? _failed;
  int _failedAttempts = 0;
  ({FrameOut frame, ui.Picture picture, ui.Picture? over, InkPresentationPath ink, CompositionPresentationPath composition})? held;
  ScreenBackdrop? _backdrop;

  bool holdsBackdrop(ui.Picture picture) => identical(_backdrop?.picture, picture);

  bool show(ui.Canvas canvas) {
    if (held case final cached?) {
      canvas.drawPicture(cached.picture);
      return true;
    }
    final shown = _shown;
    final pixels = _pixels;
    if (shown == null || pixels == null) return false;
    canvas.save();
    canvas.scale(1 / shown.ratio);
    canvas.drawImage(pixels.image, ui.Offset.zero, ui.Paint());
    canvas.restore();
    return true;
  }

  FrameOut? get shownFrame => held?.frame ?? _shown?.frame;
  bool get pending => _queue.pending;
  Future<void> get whenIdle => _queue.whenIdle;
  bool get gpu => _pixels?.gpu ?? false;
  int get imageBytes {
    final image = _pixels?.image;
    return image == null ? 0 : image.width * image.height * 4;
  }

  bool submit(ScreenUploadRequest request) {
    if (request.same(_shown)) {
      _shown = request;
      retirePending();
      request.dispose();
      return true;
    }
    if (request.same(_failed)) {
      if (_failedAttempts < 4) {
        _enqueue(request);
        return false;
      }
      retirePending();
      request.dispose();
      return false;
    }
    _failed = null;
    _failedAttempts = 0;
    _enqueue(request);
    return false;
  }

  void _enqueue(ScreenUploadRequest request) {
    for (final id in request.images.keys) {
      if (_pageRefs[id] case final refs?) _pageRefs[id] = refs + 1;
    }
    _queue.submit(request);
  }

  void _markFailed(ScreenUploadRequest request) {
    if (request.same(_failed)) {
      _failedAttempts++;
    } else {
      _failed = request;
      _failedAttempts = 1;
    }
    if (_failedAttempts < 4) frames?.changed(FrameReason.texture);
  }

  Future<Composed?> _render(ScreenUploadRequest request) async {
    _retired = false;
    _keptBytes = 0;
    final need = request.images.values.fold(request.scene.outputBytes, (sum, image) => sum + image.width * image.height * 4);
    final available = memory.limit - memory.used - need;
    final previous = _displaced.toSet();
    _displaced.clear();
    _uploaded.removeWhere((id, size) {
      if (request.images.containsKey(id)) return false;
      if (!previous.contains(id) && _displaced.length < 64 && _keptBytes + size <= 32 << 20 &&
          _keptBytes + size <= available) {
        _displaced.add(id);
        _keptBytes += size;
        return false;
      }
      compositor.drop(id);
      return true;
    });
    if (!memory.room(need, Kept.near)) {
      _lost = _lost || memory.hidden;
      _dropImages();
      retirePending();
      return null;
    }
    _making = need;
    Composed? result;
    try {
      for (final entry in request.images.entries) {
        if (_uploaded.containsKey(entry.key)) continue;
        if (!await compositor.put(entry.key, entry.value)) {
          if (_retired || _displaced.isEmpty) return null;
          _dropIdle();
          if (!await compositor.put(entry.key, entry.value)) return null;
        }
        _uploaded[entry.key] = entry.value.width * entry.value.height * 4;
        if (_retired) return null;
      }
      return result = await compositor.compose(request.scene);
    } finally {
      if (result == null) _dropImages();
    }
  }

  void _publish(ScreenUploadRequest request, Composed result) {
    _making = 0;
    _pixels?.image.dispose();
    _pixels = result;
    _uploaded.removeWhere((id, size) {
      if (_displaced.contains(id)) return false;
      if (!_pageRefs.containsKey(id) && memory.room(size, Kept.spare)) {
        _keptBytes += size;
        return false;
      }
      compositor.drop(id);
      return true;
    });
    _shown = request;
    _failed = null;
    _failedAttempts = 0;
    frames?.changed(FrameReason.texture);
  }

  void invalidate() {
    retirePending();
    if (_keptBytes > 0) _dropIdle();
    _pixels?.image.dispose();
    _pixels = null;
    _shown = null;
    _failed = null;
    _failedAttempts = 0;
    releaseHeld();
  }

  void retirePending() {
    _retired = true;
    _queue.invalidate();
  }

  void hold(
    FrameOut frame,
    ui.Picture picture, {
    ui.Picture? over,
    ScreenBackdrop? backdrop,
    required InkPresentationPath ink,
    required CompositionPresentationPath composition,
    bool retire = true,
  }) {
    if (retire) {
      invalidate();
    } else {
      releaseHeld();
    }
    _backdrop = backdrop;
    held = (frame: frame, picture: picture, over: over, ink: ink, composition: composition);
  }

  void releaseHeld() {
    held?.picture.dispose();
    held?.over?.dispose();
    _backdrop = null;
    held = null;
  }

  void dispose() {
    invalidate();
    _queue.dispose();
    trimPageImages(keep: 0);
    if (_queue.pending) {
      _queue.whenIdle.then((_) => memory.leave(this));
    } else {
      memory.leave(this);
    }
  }
}

class ScreenUploadRequest {
  ScreenUploadRequest(this.scene, this.frame, this.ratio, this.chromeKey, this.floatingKey)
    : images = {for (final entry in scene.images.entries) entry.key: entry.value.clone()};

  final VelloScene scene;
  final FrameOut frame;
  final double ratio;
  final Object chromeKey;
  final List<Object> floatingKey;
  final Map<int, ui.Image> images;

  bool same(ScreenUploadRequest? other) =>
      other != null &&
      ratio == other.ratio &&
      chromeKey == other.chromeKey &&
      listEquals(floatingKey, other.floatingKey) &&
      scene.same(other.scene);

  void dispose() {
    for (final image in images.values) {
      image.dispose();
    }
    images.clear();
  }
}
