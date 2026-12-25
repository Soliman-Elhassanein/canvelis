import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;

import '../../src/rust/api.dart' show FrameOut, SpaceKind;
import 'frame_owner.dart';
import 'frame_presenter.dart' show CompositionPresentationPath, InkPresentationPath;
import 'vello_compose.dart';
import 'vello_frame_queue.dart';

class ScreenUpload {
  ScreenUpload(this.compositor, {this.frames, this.infiniteCompositor});

  final VelloCompositor compositor;
  final VelloCompositor? infiniteCompositor;
  final FrameOwner? frames;
  final ids = VelloImageIds();
  late final _queue = VelloFrameQueue<ScreenUploadRequest, Composed>(
    (request) =>
        _render(request.frame.spaceKind == SpaceKind.infinite ? infiniteCompositor ?? compositor : compositor, request),
    publish: _publish,
    releaseRequest: (request) => request.dispose(),
    releaseResult: (result) => result.image.dispose(),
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
      final previous = _shown!;
      _shown = request;
      _queue.invalidate();
      previous.dispose();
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

  static Future<Composed?> _render(VelloCompositor compositor, ScreenUploadRequest request) async {
    final uploaded = <int>[];
    try {
      for (final entry in request.images.entries) {
        if (!await compositor.put(entry.key, entry.value)) return null;
        uploaded.add(entry.key);
      }
      return await compositor.compose(request.scene);
    } finally {
      for (final id in uploaded) {
        compositor.drop(id);
      }
    }
  }

  void _publish(ScreenUploadRequest request, Composed result) {
    _pixels?.image.dispose();
    _shown = request;
    _failed = null;
    _failedAttempts = 0;
    _pixels = result;
    frames?.changed(FrameReason.texture);
  }

  void invalidate() {
    _queue.invalidate();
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
