import 'dart:typed_data';

import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart' show coreChanged, drawStroke;
import '../../support/text_boxes.dart';

void main() {
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  const quiet = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

  Future<Uint8List> pixels(WidgetTester tester, Rect area) async {
    final image = await look(tester);
    final data = (await tester.runAsync(() => image.toByteData()))!;
    final width = image.width;
    image.dispose();
    final bytes = BytesBuilder();
    for (var y = area.top.toInt(); y < area.bottom; y++) {
      bytes.add(data.buffer.asUint8List((y * width + area.left.toInt()) * 4, area.width.toInt() * 4));
    }
    return bytes.takeBytes();
  }

  int dark(Uint8List bytes) {
    var count = 0;
    for (var i = 0; i < bytes.length; i += 4) {
      if (bytes[i] + bytes[i + 1] + bytes[i + 2] < 450) count++;
    }
    return count;
  }

  for (final (size, left) in [(const Size(375, 740), 167.0), (const Size(820, 1024), 210.0), (const Size(1280, 800), 620.0)]) {
    testWidgets('ink, pinned text and its handle keep every pixel through Pick at ${size.width}', (tester) async {
      await openCanvas(tester, size: size, settings: quiet);
      final ink = Rect.fromLTWH(left, 90, 80, 70);
      final text = Rect.fromLTWH(left, 178, 80, 72);
      expect(dark(await pixels(tester, ink)), 0);
      expect(dark(await pixels(tester, text)), 0);
      await drawStroke(tester, ink.topLeft + const Offset(10, 10), ink.bottomRight + const Offset(12, 10));
      addText('Words', at: text.topLeft + const Offset(8, 24), width: 64);
      coreChanged(tester);
      await frames(tester);
      await tester.tap(find.byTooltip('Assistant'));
      await frames(tester);
      final drawn = await pixels(tester, ink);
      final written = await pixels(tester, text);
      expect(dark(drawn), greaterThan(60));
      expect(dark(written), greaterThan(60));

      Future<void> unchanged(String when) async {
        for (var step = 0; step < 8; step++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(await pixels(tester, ink), drawn, reason: 'ink $when, step $step');
          expect(await pixels(tester, text), written, reason: 'text $when, step $step');
        }
      }

      await tester.tap(find.byTooltip('Pick from canvas'));
      await unchanged('after Pick');
      expect(find.byType(AssistantPickSurface), findsOneWidget);
      await tester.tap(find.byTooltip('Cancel picking'));
      await unchanged('after Cancel');
      expect(find.byType(AssistantPickSurface), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
