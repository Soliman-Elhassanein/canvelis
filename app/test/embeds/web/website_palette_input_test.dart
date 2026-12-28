import 'package:canvelis/embeds/helper_page_view.dart';
import 'package:canvelis/embeds/web_window.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart';
import '../../support/text_boxes.dart' show loadTextFonts;
import '../../support/web_pages.dart';

void main() {
  setUpAll(RustLib.init);
  setUpAll(loadTextFonts);

  for (final size in const [Size(375, 812), Size(820, 1100), Size(1280, 800)]) {
    testWidgets('the first mouse click opens a website below the Pen palette without drawing at ${size.width}', (tester) async {
      final canvas = WebCanvas(tester, size: size);
      await canvas.show();
      final palette = find.byKey(const ValueKey('floating-palette'));
      final top = tester.getRect(palette).bottom + 16;
      const address = 'https://local.example/';
      final id = core.addWeb(name: 'local.example', address: address, rect: [(size.width - 340) / 2, top, 340, 260]);
      expect(id, isNotNull);
      coreChanged(tester);
      await tester.pump();
      await tester.pump();

      void checkCanvas() {
        final dock = tester.widget<CanvasDock>(find.byType(CanvasDock));
        expect(dock.selectedTool, core.Tool.draw);
        expect(dock.handSelected, isFalse);
        expect(tester.getRect(palette).overlaps(tester.getRect(find.byType(WebWindow))), isFalse);
        expect(core.debugSessionStats().strokeCount, BigInt.zero);
        expect(core.gestureActive(), isFalse);
      }

      checkCanvas();
      final open = find.text('Open local.example');
      expect(open.hitTestable(), findsOneWidget);
      expect(canvas.pages, isEmpty);
      await canvas.press(tester.getCenter(open));
      final page = canvas.pages.single;
      expect(page.address, address);
      expect(page.helper.opened, 1);
      expect(page.all('press'), isEmpty);
      expect(open, findsNothing);
      checkCanvas();

      page.loaded();
      await tester.pump();
      final view = tester.renderObject<RenderBox>(find.byType(HelperPageView));
      const point = Offset(280, 48);
      await canvas.press(view.localToGlobal(point));
      expect(page.all('press').map((event) => (event['x'], event['y'], event['button'], event['up'])), [
        (280, 48, 0, false),
        (280, 48, 0, true),
      ]);
      expect(page.all('touch'), isEmpty);
      expect(canvas.pages.single, same(page));
      checkCanvas();
      await canvas.close();
    }, variant: onLinux);
  }
}
