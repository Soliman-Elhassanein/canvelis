import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;

import 'picture_memory.dart';
import 'vello_screen_ink.dart';

typedef BackdropRun = ({List<Object?>? content, void Function(ui.Canvas canvas) draw});

typedef _KeptRun = ({List<Object?> content, ui.Picture picture, InkCost cost, int bytes});

class DragBackdrop implements PictureHolder {
  DragBackdrop(this.memory) {
    memory.join(this);
  }

  static const _vertexBytes = 28;
  static const _runBytes = 4 * _vertexBytes + 6 * 2;

  final PictureMemory memory;
  List<_KeptRun> _kept = [];

  @override
  int bytes = 0;

  @override
  void letGo(Kept rank, int bytes) => clear();

  void clear() {
    _kept.forEach(_drop);
    _kept = [];
  }

  void _drop(_KeptRun run) {
    run.picture.dispose();
    bytes -= run.bytes;
  }

  void paint(ui.Canvas canvas, ScreenInk ink, Iterable<BackdropRun> runs) {
    final before = _kept;
    _kept = [];
    try {
      for (final (:content, :draw) in runs) {
        if (content == null) {
          draw(canvas);
          continue;
        }
        final at = before.indexWhere((run) => listEquals(run.content, content));
        if (at < 0) {
          _record(canvas, ink, content, draw);
          continue;
        }
        final run = before.removeAt(at);
        _kept.add(run);
        ink.chargeReplay(run.cost);
        canvas.drawPicture(run.picture);
      }
    } finally {
      before.forEach(_drop);
    }
  }

  void _record(ui.Canvas canvas, ScreenInk ink, List<Object?> content, void Function(ui.Canvas) draw) {
    final before = ink.usage;
    final recorder = ui.PictureRecorder();
    try {
      draw(ui.Canvas(recorder));
    } catch (_) {
      recorder.endRecording().dispose();
      rethrow;
    }
    final picture = recorder.endRecording();
    canvas.drawPicture(picture);
    final cost = (pixels: ink.usage.pixels - before.pixels, runs: ink.usage.runs - before.runs);
    final size = picture.approximateBytesUsed + cost.runs * _runBytes;
    if (cost.runs == 0 || !memory.room(size, Kept.spare)) {
      picture.dispose();
      return;
    }
    _kept.add((content: content, picture: picture, cost: cost, bytes: size));
    bytes += size;
  }

  void dispose() {
    clear();
    memory.leave(this);
  }
}
