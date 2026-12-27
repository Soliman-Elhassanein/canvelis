import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;

import '../../src/rust/api.dart' show FrameOut;
import 'frame_owner.dart';
import 'frame_presenter.dart' show CompositionPresentationPath, InkPresentationPath;
import 'picture_memory.dart';
import 'vello_compose.dart';
import 'vello_frame_queue.dart';

class ScreenUpload implements PictureHolder {
  ScreenUpload(this.compositor, {this.frames, PictureMemory? memory}) : memory = memory ?? PictureMemory() {
    this.memory.join(this);
  }

  final PictureMemory memory;
  final _uploaded = <int>{};
  int _keptBytes = 0;

  @override
  int get bytes => _keptBytes;

  @override
  void letGo(Kept rank, int bytes) {
    if (_keptBytes > 0) _dropImages();
  }

  void _dropImages() {
    _uploaded.forEach(compositor.drop);
    _uploaded.clear();
    _keptBytes = 0;
  }

  final VelloCompositor compositor;
  final FrameOwner? frames;
  final ids = VelloImageIds();
  late final _queue = VelloFrameQueue<ScreenUploadRequest, Composed>(
    _render,
    publish: _publish,
    releaseRequest: (request) => request.dispose(),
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
      _queue.invalidate();
      request.dispose();
      return true;
    }
    if (request.same(_failed)) {
      if (_failedAttempts < 4) {
        _queue.submit(request);
        return false;
      }
      _queue.invalidate();
      request.dispose();
      return false;
    }
    _failed = null;
    _failedAttempts = 0;
    _queue.submit(request);
    return false;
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
    _keptBytes = 0;
    _uploaded.removeWhere((id) {
      if (request.images.containsKey(id)) return false;
      compositor.drop(id);
      return true;
    });
    Composed? result;
    try {
      for (final entry in request.images.entries) {
        if (_uploaded.contains(entry.key)) continue;
        if (!await compositor.put(entry.key, entry.value)) return null;
        _uploaded.add(entry.key);
      }
      return result = await compositor.compose(request.scene);
    } finally {
      if (result == null) _dropImages();
    }
  }

  void _publish(ScreenUploadRequest request, Composed result) {
    _uploaded.removeWhere((id) {
      final image = request.images[id]!;
      final size = image.width * image.height * 4;
      if (!request.pageText.contains(id) && memory.room(size, Kept.spare)) {
        _keptBytes += size;
        return false;
      }
      compositor.drop(id);
      return true;
    });
    _pixels?.image.dispose();
    _shown = request;
    _failed = null;
    _failedAttempts = 0;
    _pixels = result;
    frames?.changed(FrameReason.texture);
  }

  void invalidate() {
    _queue.invalidate();
    if (_keptBytes > 0) _dropImages();
    _pixels?.image.dispose();
    _pixels = null;
    _shown = null;
    _failed = null;
    _failedAttempts = 0;
    releaseHeld();
  }

  void retirePending() => _queue.invalidate();

  void hold(
    FrameOut frame,
    ui.Picture picture, {
    ui.Picture? over,
    required InkPresentationPath ink,
    required CompositionPresentationPath composition,
    bool retire = true,
  }) {
    if (retire) {
      invalidate();
    } else {
      releaseHeld();
    }
    held = (frame: frame, picture: picture, over: over, ink: ink, composition: composition);
  }

  void releaseHeld() {
    held?.picture.dispose();
    held?.over?.dispose();
    held = null;
  }

  void dispose() {
    invalidate();
    _queue.dispose();
    memory.leave(this);
  }
}

class ScreenUploadRequest {
  ScreenUploadRequest(this.scene, this.frame, this.ratio, this.chromeKey, this.floatingKey, {this.pageText = const {}})
    : images = {for (final entry in scene.images.entries) entry.key: entry.value.clone()};

  final VelloScene scene;
  final FrameOut frame;
  final double ratio;
  final Object chromeKey;
  final List<Object> floatingKey;
  final Map<int, ui.Image> images;
  final Set<int> pageText;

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
