import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;

import 'picture_memory.dart';
import 'vello_screen_ink.dart';

typedef _Band = ({Uint32List runs, ui.Picture picture, int bytes});

class LiveRunBands implements PictureHolder {
  LiveRunBands(this.memory) {
    memory.join(this);
  }

  final PictureMemory memory;
  final _bands = <int, _Band>{};
  (int, int, double)? _placement;
  int reused = 0;

  @override
  int bytes = 0;

  @override
  void letGo(Kept rank, int bytes) => clear();

  void clear() {
    for (final band in _bands.values) {
      band.picture.dispose();
    }
    _bands.clear();
    bytes = 0;
    reused = 0;
    _placement = null;
  }

  void dispose() {
    clear();
    memory.leave(this);
  }

  void draw(ui.Canvas canvas, Uint32List runs, int x, int y, double ratio) {
    if (runs.length < 4096 * 4 || memory.hidden) {
      clear();
      ScreenInk.drawRuns(canvas, runs, x, y, ui.BlendMode.srcOver, ratio);
      return;
    }
    final placement = (x, y, ratio);
    if (_placement != placement) clear();
    _placement = placement;
    reused = 0;
    var visible = 0;
    var start = 0;
    while (start < runs.length) {
      final band = runs[start + 2] ~/ 32;
      visible |= 1 << band;
      var end = start + 4;
      while (end < runs.length && runs[end + 2] ~/ 32 == band) {
        end += 4;
      }
      final part = Uint32List.sublistView(runs, start, end);
      final kept = _bands[band];
      if (kept != null && listEquals(kept.runs, part)) {
        canvas.drawPicture(kept.picture);
        reused += part.length ~/ 4;
      } else {
        if (kept != null) {
          _bands.remove(band);
          _release(kept);
        }
        final recorder = ui.PictureRecorder();
        ScreenInk.drawRuns(ui.Canvas(recorder), part, x, y, ui.BlendMode.srcOver, ratio);
        final picture = recorder.endRecording();
        canvas.drawPicture(picture);
        final count = part.length ~/ 4;
        final vertexBytes = count * (4 * 28 + 6 * 2) + ((count + 4095) ~/ 4096) * 64;
        final cost = part.lengthInBytes + picture.approximateBytesUsed + vertexBytes;
        if (memory.room(cost, Kept.spare)) {
          _bands[band] = (runs: Uint32List.fromList(part), picture: picture, bytes: cost);
          bytes += cost;
        } else {
          picture.dispose();
        }
      }
      start = end;
    }
    _bands.removeWhere((band, kept) {
      if ((visible & (1 << band)) != 0) return false;
      _release(kept);
      return true;
    });
  }

  void _release(_Band band) {
    band.picture.dispose();
    bytes -= band.bytes;
  }
}
