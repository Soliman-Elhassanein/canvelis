import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/edge_slices.dart';
import 'package:canvelis/src/rust/api.dart' show InkMark;
import 'package:flutter_test/flutter_test.dart';

void main() {
  const window = ui.Size(80, 60);
  const cell = 5;

  void pattern(ui.Canvas canvas, ui.Rect part, ui.Offset content) {
    canvas
      ..save()
      ..clipRect(part, doAntiAlias: false);
    final first = part.topLeft - content;
    for (var x = (first.dx / cell).floor(); x * cell < part.right - content.dx; x++) {
      for (var y = (first.dy / cell).floor(); y * cell < part.bottom - content.dy; y++) {
        canvas.drawRect(
          ui.Rect.fromLTWH(content.dx + x * cell, content.dy + y * cell, cell * 1.0, cell * 1.0),
          ui.Paint()
            ..isAntiAlias = false
            ..color = ui.Color.fromARGB(128, x * 37 % 256, y * 53 % 256, 90),
        );
      }
    }
    canvas.restore();
  }

  Future<List<int>> pixels(double ratio, void Function(ui.Canvas canvas) paint) async {
    final recorder = ui.PictureRecorder();
    paint(ui.Canvas(recorder)..scale(ratio));
    final image = await recorder.endRecording().toImage((window.width * ratio).round(), (window.height * ratio).round());
    final bytes = (await image.toByteData())!.buffer.asUint32List();
    image.dispose();
    return bytes;
  }

  ui.Rect keptOf(ui.Offset moved, double ratio) {
    final (x, y) = (moved.dx * ratio, moved.dy * ratio);
    final (width, height) = (window.width * ratio, window.height * ratio);
    return ui.Rect.fromLTRB(
      x > 0 ? (x + 1).ceilToDouble() / ratio : 0,
      y > 0 ? (y + 1).ceilToDouble() / ratio : 0,
      x < 0 ? (x + width - 1).floorToDouble() / ratio : window.width,
      y < 0 ? (y + height - 1).floorToDouble() / ratio : window.height,
    );
  }

  test('kept slices show what drawing every edge anew shows, for any pan', () async {
    for (final ratio in [1.0, 2.0]) {
      final random = math.Random(7);
      final edges = EdgeSlices();
      var at = ui.Offset.zero, picture = ui.Offset.zero;
      var asked = 0.0, whole = 0.0;
      for (var frame = 0; frame < 160; frame++) {
        final heading = frame ~/ 20;
        at += ui.Offset(((heading % 3) - 1) * random.nextInt(4) / ratio, ((heading ~/ 3 % 3) - 1) * random.nextInt(4) / ratio);
        if (frame % 9 == 8 || (at - picture).dx.abs() > 50 || (at - picture).dy.abs() > 40) picture = at;
        final kept = keptOf(at - picture, ratio);
        final now = at;
        final drawn = await pixels(ratio, (canvas) => edges.paint(
          canvas,
          mark: InkMark(id: BigInt.one, scale: 1, x: now.dx, y: now.dy),
          kept: kept,
          viewport: window,
          ratio: ratio,
          look: 'same',
          draw: (canvas, part, nudge) {
            asked += part.width * part.height;
            pattern(canvas, part, now + nudge);
            return true;
          },
        ));
        whole += window.width * window.height - kept.width * kept.height;
        final wanted = await pixels(ratio, (canvas) => pattern(
            canvas..clipRect(kept, clipOp: ui.ClipOp.difference, doAntiAlias: false), ui.Offset.zero & window, now));
        expect(drawn, wanted, reason: 'frame $frame at $now, ratio $ratio');
      }
      expect(asked, lessThan(whole / 2), reason: 'only new slices are drawn');
    }
  });

  test('a slow pan draws one band at each side it uncovers', () {
    final edges = EdgeSlices();
    for (var frame = 1; frame <= 40; frame++) {
      final moved = ui.Offset(frame * 0.53, frame * 0.37);
      final parts = <ui.Rect>[];
      edges.paint(
        ui.Canvas(ui.PictureRecorder()),
        mark: InkMark(id: BigInt.one, scale: 1, x: moved.dx, y: moved.dy),
        kept: keptOf(moved, 2),
        viewport: window,
        ratio: 2,
        look: 'same',
        draw: (canvas, part, nudge) {
          parts.add(part);
          return true;
        },
      );
      expect(parts.length, lessThanOrEqualTo(2), reason: 'frame $frame: $parts');
    }
  });

  test('a zoom, another look or cleared slices draw every edge anew', () {
    final edges = EdgeSlices();
    final asked = <ui.Rect>[];
    void paint(double x, {double scale = 1, String look = 'light'}) {
      asked.clear();
      edges.paint(
        ui.Canvas(ui.PictureRecorder()),
        mark: InkMark(id: BigInt.one, scale: scale, x: x, y: 0),
        kept: ui.Rect.fromLTRB(x, 0, window.width, window.height),
        viewport: window,
        ratio: 1,
        look: look,
        draw: (canvas, part, nudge) {
          asked.add(part);
          return true;
        },
      );
    }

    paint(20);
    expect(asked, [const ui.Rect.fromLTRB(0, 0, 22, 60)]);
    paint(24);
    expect(asked, [const ui.Rect.fromLTRB(0, 0, 4, 60)]);
    paint(24);
    expect(asked, isEmpty);
    paint(24, look: 'dark');
    expect(asked, [const ui.Rect.fromLTRB(0, 0, 26, 60)]);
    paint(24, scale: 2, look: 'dark');
    expect(asked, [const ui.Rect.fromLTRB(0, 0, 26, 60)]);
    edges.clear();
    paint(24, scale: 2, look: 'dark');
    expect(asked, [const ui.Rect.fromLTRB(0, 0, 26, 60)]);
  });
}
