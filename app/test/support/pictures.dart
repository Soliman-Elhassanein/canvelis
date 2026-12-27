import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> pngOf(int width, int height, void Function(ui.Canvas) draw) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return png;
}

Future<Uint8List> coverPng() => pngOf(16, 16, (canvas) {
  canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 16, 16), ui.Paint()..color = const ui.Color(0xFF2E5C9A));
  canvas.drawCircle(const ui.Offset(8, 8), 5, ui.Paint()..color = const ui.Color(0xFFF5C518));
});

Future<Uint8List> quartersPng(int lastColor) => pngOf(64, 64, (canvas) {
  for (final (i, color) in [0xFFE53935, 0xFF1E88E5, 0xFF43A047, lastColor].indexed) {
    canvas.drawRect(ui.Rect.fromLTWH(i % 2 * 32, i ~/ 2 * 32, 32, 32), ui.Paint()..color = ui.Color(color));
  }
});

Future<Uint8List> bandPng() => pngOf(96, 32, (canvas) {
  canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 48, 32), ui.Paint()..color = const ui.Color(0xFF6D4C41));
  canvas.drawRect(const ui.Rect.fromLTWH(48, 0, 48, 32), ui.Paint()..color = const ui.Color(0xFF00ACC1));
});

Future<List<int>> addImages(List<Uint8List> images, (double, double) at) async {
  final ticket = core.beginAddImages(at: at);
  final items = <core.IntakeItem>[];
  for (final bytes in images) {
    final result = await core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket), icc: null);
    items.add(result.item!);
  }
  final outcome = core.addImages(ticket: ticket, items: items);
  expect(outcome.status, core.AddStatus.added);
  core.selectEmbeds(ids: []);
  return outcome.added;
}

var _strokes = 0;
void inkLine(double x0, double y0, double x1, double y1) {
  final id = BigInt.from(++_strokes);
  final start = _strokes * 20000;
  core.pointerDown(id: id, x: x0, y: y0, tUs: BigInt.from(start));
  for (var i = 1; i <= 4; i++) {
    core.pointerMove(id: id, x: x0 + (x1 - x0) * i / 4, y: y0 + (y1 - y0) * i / 4, tUs: BigInt.from(start + i * 3000));
  }
  core.pointerUp(id: id, tUs: BigInt.from(start + 15000));
}
