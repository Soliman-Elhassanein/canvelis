import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class InkLayer {
  InkLayer(this.onSamples) {
    if (supported) channel.setMethodCallHandler(_handle);
  }

  static const channel = MethodChannel('ink_layer');
  static bool get supported =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);
  static bool get enabledByDefault =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  final void Function(List<Map<Object?, Object?>>) onSamples;
  bool enabled = false;

  Future<void> _handle(MethodCall call) async {
    if (call.method != 'samples') return;
    final batch = (call.arguments as List<Object?>)
        .map((sample) => Map<Object?, Object?>.from(sample as Map<Object?, Object?>))
        .toList();
    onSamples(batch);
  }

  Future<void> setEnabled(bool value) async {
    if (!supported) return;
    enabled = value;
    await channel.invokeMethod<void>('setEnabled', value);
  }

  Future<void> setPrediction(bool value) async {
    if (supported && enabled) await channel.invokeMethod<void>('setPrediction', value);
  }

  Future<void> setCanvasTop(double top) async {
    if (supported && defaultTargetPlatform == TargetPlatform.android) {
      await channel.invokeMethod<void>('setCanvasTop', top);
    }
  }

  Future<void> setPaletteBounds(Rect? bounds) async {
    if (!supported) return;
    await channel.invokeMethod<void>('setPaletteBounds', bounds == null ? null : [
      bounds.center.dx, bounds.center.dy, bounds.width / 2, bounds.height / 2,
    ]);
  }

  double? _canvasTop;
  Rect? _paletteBounds;
  List<Rect> _controls = const [];

  void followCompactControls(List<Rect> bounds) {
    if (!enabled || listEquals(bounds, _controls)) return;
    _controls = bounds;
    unawaited(channel.invokeMethod<void>('setCompactControls', <double>[
      for (final box in bounds) ...[box.left, box.top, box.right, box.bottom],
    ]));
  }

  List<Rect> _pdfPages = const [];

  void followPdfPages(List<Rect> pages) {
    if (!enabled || listEquals(pages, _pdfPages)) return;
    _pdfPages = pages;
    unawaited(channel.invokeMethod<void>('setPdfPages', <double>[
      for (final page in pages) ...[page.left, page.top, page.right, page.bottom],
    ]));
  }

  void followCanvasTop(double top) {
    if (top == _canvasTop) return;
    _canvasTop = top;
    unawaited(setCanvasTop(top));
  }

  void followPalette(Rect? bounds) {
    if (!enabled || bounds == _paletteBounds) return;
    _paletteBounds = bounds;
    unawaited(setPaletteBounds(bounds));
  }

  Future<void> clear() async {
    if (supported && enabled) await channel.invokeMethod<void>('clear');
  }

  void dispose() {
    if (supported) channel.setMethodCallHandler(null);
  }
}
