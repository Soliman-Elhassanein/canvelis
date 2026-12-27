import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> makePng(WidgetTester tester, int width, int height, Color color) async {
  return (await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), Paint()..color = color);
    canvas.drawLine(
      Offset(0, height * 0.5),
      Offset(width.toDouble(), height * 0.5),
      Paint()
        ..color = BrandTokens.light.penTip
        ..strokeWidth = 6,
    );
    final image = await recorder.endRecording().toImage(width, height);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return data!.buffer.asUint8List();
  }))!;
}

Future<int> registerPng(WidgetTester tester, Uint8List bytes) async {
  final budget = core.pageImageBudget();
  final intake = (await tester.runAsync(() => core.intakeBytes(bytes: bytes, budgetLeft: budget)))!;
  return core.registerPageImages(items: [intake.item!]).single;
}
