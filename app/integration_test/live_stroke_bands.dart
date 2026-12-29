import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:flutter/foundation.dart' show listEquals;

const compareLiveBands = bool.fromEnvironment('LIVE_STROKE_BANDS');

class _Bands {
  _Bands(this.ratio);

  final double ratio;
  final _kept = <int, (Uint32List, ui.Picture)>{};

  int draw(ui.Canvas canvas, Uint32List runs) {
    final visible = <int>{};
    var reused = 0;
    var start = 0;
    while (start < runs.length) {
      final band = runs[start + 2] ~/ 32;
      if (!visible.add(band)) throw StateError('Unordered run bands');
      var end = start + 4;
      while (end < runs.length && runs[end + 2] ~/ 32 == band) {
        end += 4;
      }
      final slice = Uint32List.sublistView(runs, start, end);
      final kept = _kept[band];
      if (kept != null && listEquals(kept.$1, slice)) {
        canvas.drawPicture(kept.$2);
        reused += slice.length ~/ 4;
      } else {
        final recorder = ui.PictureRecorder();
        ScreenInk.drawRuns(ui.Canvas(recorder), slice, 0, 0, ui.BlendMode.srcOver, ratio);
        final picture = recorder.endRecording();
        kept?.$2.dispose();
        _kept[band] = (Uint32List.fromList(slice), picture);
        canvas.drawPicture(picture);
      }
      start = end;
    }
    _kept.removeWhere((band, entry) {
      if (visible.contains(band)) return false;
      entry.$2.dispose();
      return true;
    });
    return reused;
  }

  void dispose() {
    for (final entry in _kept.values) {
      entry.$2.dispose();
    }
  }
}

Future<List<Map<String, int>>> compareBands(List<Uint32List> samples, double ratio) async {
  final cache = _Bands(ratio);
  final results = <Map<String, int>>[];
  try {
    for (final (i, runs) in samples.indexed) {
      final row = {'input_runs': runs.length ~/ 4};
      Future<Uint8List> render(bool reuse) async {
        final name = reuse ? 'bands' : 'full';
        final clock = Stopwatch()..start();
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder)..scale(ratio);
        if (reuse) {
          row['reused_runs'] = cache.draw(canvas, runs);
        } else {
          ScreenInk.drawRuns(canvas, runs, 0, 0, ui.BlendMode.srcOver, ratio);
        }
        final picture = recorder.endRecording();
        final recorded = clock.elapsedMicroseconds;
        row['${name}_record_us'] = recorded;
        try {
          final image = await picture.toImage(1024, 1024);
          final rendered = clock.elapsedMicroseconds;
          row['${name}_to_image_us'] = rendered - recorded;
          row['${name}_record_to_image_us'] = rendered;
          try {
            final data = (await image.toByteData())!;
            row['${name}_readback_us'] = clock.elapsedMicroseconds - rendered;
            return Uint8List.sublistView(data);
          } finally {
            image.dispose();
          }
        } finally {
          picture.dispose();
        }
      }

      final a = await render(i.isOdd);
      final b = await render(i.isEven);
      if (!listEquals(a, b)) {
        final offset = Iterable<int>.generate(a.length).firstWhere((j) => a[j] != b[j]);
        throw StateError('Run replay sample $i differs at pixel (${offset ~/ 4 % 1024}, ${offset ~/ 4096})');
      }
      row['record_saved_us'] = row['full_record_us']! - row['bands_record_us']!;
      row['to_image_saved_us'] = row['full_to_image_us']! - row['bands_to_image_us']!;
      row['record_to_image_saved_us'] = row['full_record_to_image_us']! - row['bands_record_to_image_us']!;
      results.add(row);
    }
    return results;
  } finally {
    cache.dispose();
  }
}
