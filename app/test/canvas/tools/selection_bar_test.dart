import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/floating_embeds.dart' show addImage, settings;
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

void main() {
  setUpAll(RustLib.init);
  setUpAll(loadTextFonts);
  for (final mode in core.SelectMode.values) {
    testWidgets('$mode paints its dashes and tint over a pinned title', (tester) async {
      const size = Size(1280, 800);
      await openCanvas(tester, size: size, settings: settings);
      await addImage(tester, zoom: 5);
      final bar = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero).pinned.single.bar(size)!;
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: mode);
      core.pointerDown(id: BigInt.one, x: 600, y: 160, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 600, y: 395, tUs: BigInt.from(10000));
      core.pointerMove(id: BigInt.one, x: 730, y: 395, tUs: BigInt.from(20000));
      coreChanged(tester);
      await frames(tester);
      await keep(tester, mode.name);
      final image = await look(tester);
      final data = (await tester.runAsync(() => image.toByteData()))!;
      int channel(int x, int y, int c) => data.getUint8((y * image.width + x) * 4 + c);
      final y = bar.center.dy.round();
      final dashes = [for (var i = y - 16; i <= y + 16; i++) channel(600, i, 2) - channel(600, i, 0)];
      expect(dashes.any((blue) => blue > 30), isTrue);
      expect(dashes.any((blue) => blue < 0), isTrue);
      expect(channel(625, y, 0), lessThan(channel(740, y, 0)));
      image.dispose();
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(30000));
    });
  }
}
