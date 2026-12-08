// Writes brand/*.svg and every platform icon from EndlessSheetPainter.
// Run from app/: flutter test tool/brand/generate_brand_assets_test.dart
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/endless_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// How the logo sits in the square image.
enum _Fit {
  /// Rounded tile filling the image, transparent corners (desktop, legacy Android, web).
  rounded,

  /// Square tile filling the image; the platform applies its own mask (iOS, web maskable center).
  fullBleed,

  /// Rounded tile at 80% with transparent padding (macOS).
  padded,

  /// Adaptive foreground: the tile at 72/108 of the image over a transparent margin.
  adaptiveForeground,

  /// Adaptive monochrome: white sheets and dot only, at 72/108.
  adaptiveMonochrome,

  /// Web maskable: ink everywhere, the tile at 80% so circle masks keep it whole.
  maskable,
}

Future<Uint8List> _png(int px, _Fit fit) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final size = px.toDouble();
  final small = px <= 32;
  void tile(double scale, {bool rounded = true, bool monochrome = false}) {
    final side = size * scale;
    canvas.save();
    canvas.translate((size - side) / 2, (size - side) / 2);
    EndlessSheetPainter(small: small, rounded: rounded, monochrome: monochrome)
        .paint(canvas, Size.square(side));
    canvas.restore();
  }

  switch (fit) {
    case _Fit.rounded:
      tile(1);
    case _Fit.fullBleed:
      tile(1, rounded: false);
    case _Fit.padded:
      tile(0.8);
    case _Fit.adaptiveForeground:
      tile(72 / 108, rounded: false);
    case _Fit.adaptiveMonochrome:
      tile(72 / 108, rounded: false, monochrome: true);
    case _Fit.maskable:
      canvas.drawRect(Rect.fromLTWH(0, 0, size, size), Paint()..color = BrandTokens.light.ink);
      tile(0.8, rounded: false);
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(px, px);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return bytes!.buffer.asUint8List();
}

/// An ICO container holding one PNG per size (Windows Vista and later read PNG entries).
Uint8List _ico(List<(int, Uint8List)> entries) {
  final header = BytesBuilder()
    ..add(_u16(0))
    ..add(_u16(1))
    ..add(_u16(entries.length));
  var offset = 6 + 16 * entries.length;
  final directory = BytesBuilder();
  for (final (px, png) in entries) {
    directory
      ..addByte(px >= 256 ? 0 : px)
      ..addByte(px >= 256 ? 0 : px)
      ..addByte(0)
      ..addByte(0)
      ..add(_u16(1))
      ..add(_u16(32))
      ..add(_u32(png.length))
      ..add(_u32(offset));
    offset += png.length;
  }
  final out = BytesBuilder()
    ..add(header.takeBytes())
    ..add(directory.takeBytes());
  for (final (_, png) in entries) {
    out.add(png);
  }
  return out.takeBytes();
}

List<int> _u16(int v) => [v & 0xFF, (v >> 8) & 0xFF];
List<int> _u32(int v) => [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

void _write(String path, List<int> bytes) {
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);
}

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

void main() {
  testWidgets('generate brand assets', (tester) async {
    await tester.runAsync(() async {
      _write('../brand/logo.svg', EndlessSheetPainter.toSvg().codeUnits);
      _write('../brand/logo-small.svg', EndlessSheetPainter.toSvg(small: true).codeUnits);
      _write('../brand/logo-animated.svg', EndlessSheetPainter.toSvg(animate: true).codeUnits);

      for (final px in [16, 24, 32, 48, 64, 128, 256, 512]) {
        _write('../packaging/linux/icons/hicolor/${px}x$px/apps/canvelis.png', await _png(px, _Fit.rounded));
      }
      _write('../packaging/linux/icons/hicolor/scalable/apps/canvelis.svg', EndlessSheetPainter.toSvg().codeUnits);

      _write('windows/runner/resources/app_icon.ico', _ico([
        for (final px in [16, 24, 32, 48, 64, 256]) (px, await _png(px, _Fit.rounded)),
      ]));

      const res = 'android/app/src/main/res';
      for (final (density, legacy, adaptive) in [
        ('mdpi', 48, 108), ('hdpi', 72, 162), ('xhdpi', 96, 216), ('xxhdpi', 144, 324), ('xxxhdpi', 192, 432),
      ]) {
        _write('$res/mipmap-$density/ic_launcher.png', await _png(legacy, _Fit.rounded));
        _write('$res/mipmap-$density/ic_launcher_foreground.png', await _png(adaptive, _Fit.adaptiveForeground));
        _write('$res/mipmap-$density/ic_launcher_monochrome.png', await _png(adaptive, _Fit.adaptiveMonochrome));
      }
      _write('$res/mipmap-anydpi-v26/ic_launcher.xml', '''<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/ic_launcher_background"/>
    <foreground android:drawable="@mipmap/ic_launcher_foreground"/>
    <monochrome android:drawable="@mipmap/ic_launcher_monochrome"/>
</adaptive-icon>
'''.codeUnits);
      _write('$res/values/ic_launcher_background.xml', '''<?xml version="1.0" encoding="utf-8"?>
<resources>
    <color name="ic_launcher_background">${_hex(BrandTokens.light.ink)}</color>
</resources>
'''.codeUnits);

      _write('web/favicon.png', await _png(32, _Fit.rounded));
      _write('web/icons/Icon-192.png', await _png(192, _Fit.rounded));
      _write('web/icons/Icon-512.png', await _png(512, _Fit.rounded));
      _write('web/icons/Icon-maskable-192.png', await _png(192, _Fit.maskable));
      _write('web/icons/Icon-maskable-512.png', await _png(512, _Fit.maskable));

      const ios = 'ios/Runner/Assets.xcassets/AppIcon.appiconset';
      for (final (name, px) in [
        ('Icon-App-1024x1024@1x', 1024), ('Icon-App-20x20@1x', 20), ('Icon-App-20x20@2x', 40),
        ('Icon-App-20x20@3x', 60), ('Icon-App-29x29@1x', 29), ('Icon-App-29x29@2x', 58),
        ('Icon-App-29x29@3x', 87), ('Icon-App-40x40@1x', 40), ('Icon-App-40x40@2x', 80),
        ('Icon-App-40x40@3x', 120), ('Icon-App-60x60@2x', 120), ('Icon-App-60x60@3x', 180),
        ('Icon-App-76x76@1x', 76), ('Icon-App-76x76@2x', 152), ('Icon-App-83.5x83.5@2x', 167),
      ]) {
        _write('$ios/$name.png', await _png(px, _Fit.fullBleed));
      }
      for (final px in [16, 32, 64, 128, 256, 512, 1024]) {
        _write('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_$px.png', await _png(px, _Fit.padded));
      }
    });
  });
}
