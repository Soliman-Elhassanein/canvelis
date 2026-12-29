import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('dense runs retain earlier colors, positions and a partial tail', () async {
    final runs = Uint32List(8193 * 4);
    for (var i = 0; i < 8193; i++) {
      final x = i % 128;
      runs[i * 4] = x;
      runs[i * 4 + 1] = x + 1;
      runs[i * 4 + 2] = i ~/ 128;
      runs[i * 4 + 3] = i < 4096 ? 0xffff0000 : i < 8192 ? 0x8000ff00 : 0xff0000ff;
    }

    Future<Uint8List> pixels(int batch) async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder)..scale(1.5);
      for (var start = 0; start < runs.length; start += batch * 4) {
        final end = start + batch * 4;
        final slice = Uint32List.sublistView(runs, start, end > runs.length ? runs.length : end);
        ScreenInk.drawRuns(canvas, slice, 1, 2, ui.BlendMode.srcOver, 1.5);
      }
      final picture = recorder.endRecording();
      final image = await picture.toImage(130, 68);
      final data = await image.toByteData();
      image.dispose();
      picture.dispose();
      return data!.buffer.asUint8List();
    }

    final result = await pixels(8193);
    expect(result, orderedEquals(await pixels(1024)));
    List<int> pixel(int x, int y) {
      final offset = (130 * y + x) * 4;
      return result.sublist(offset, offset + 4);
    }

    expect(pixel(1, 2), [255, 0, 0, 255]);
    expect(pixel(128, 65), [0, 128, 0, 128]);
    expect(pixel(1, 66), [0, 0, 255, 255]);
    expect(pixel(2, 66), [0, 0, 0, 0]);
  });
}
