import 'package:canvelis/embeds/helper_page_view.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/web_pages.dart';

void main() {
  Future<FakePage> open(WidgetTester tester) async {
    final page = FakePage.at('https://local.example/');
    final focus = FocusNode();
    addTearDown(page.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(MaterialApp(home: HelperPageView(page: page, focus: focus, accepts: (_) => true, zoom: 1)));
    return page;
  }

  const at = Offset(80, 60);
  testWidgets('helper preserves right and middle mouse drag modifiers', (tester) async {
    final page = await open(tester);
    for (final (buttons, held, button) in [(kSecondaryMouseButton, 1 << 6, 1), (kMiddleMouseButton, 1 << 5, 2)]) {
      final drag = await tester.startGesture(at, kind: PointerDeviceKind.mouse, buttons: buttons);
      await drag.moveBy(const Offset(40, 0));
      expect(page.all('move').last['held'], held);
      await drag.up();
      expect(page.all('press').last['button'], button);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
    testWidgets('helper keeps a $kind drag primary across barrel changes, cancel and retry', (tester) async {
      final page = await open(tester);
      for (final (pointer, barrel) in [(71, kPrimaryStylusButton), (72, kSecondaryStylusButton)]) {
        page.helper.told.clear();
        final drag = await tester.startGesture(at, pointer: pointer, kind: kind);
        await drag.moveBy(const Offset(40, 0));
        expect(page.all('press').single['up'], isFalse);
        await drag.updateWithCustomEvent(PointerMoveEvent(
          pointer: pointer, kind: kind, position: const Offset(130, 60), delta: const Offset(10, 0),
          buttons: kPrimaryButton | barrel,
        ));
        expect(page.all('move').last, containsPair('x', 130));
        expect(page.all('move').last['held'], 1 << 4);
        await drag.updateWithCustomEvent(PointerCancelEvent(pointer: pointer));
        expect(page.all('press').last['x'], lessThan(0));
        expect(page.all('press').last['held'], 0);
        await tester.tapAt(at, kind: kind);
        expect(page.all('press').map((press) => press['up']), [false, true, false, true]);
        expect(page.all('press').last['count'], 1);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('helper drops cancelled $kind taps and keeps the next click single', (tester) async {
      final page = await open(tester);
      final pen = await tester.startGesture(at, kind: kind);
      await pen.moveBy(const Offset(1, 1));
      await pen.cancel();
      expect(page.all('press'), isEmpty);
      for (final button in [kPrimaryStylusButton, kSecondaryStylusButton]) {
        await tester.tapAt(at, kind: kind, buttons: kPrimaryButton | button);
      }
      expect(page.all('press'), isEmpty);
      await tester.tapAt(at, kind: kind);
      expect(page.all('press').map((press) => press['up']), [false, true]);
      expect(page.all('press').map((press) => press['count']), [1, 1]);
      expect(page.all('press').last['x'], 80);
      page.helper.told.clear();
      final drag = await tester.startGesture(at, kind: kind);
      await drag.moveBy(const Offset(40, 0));
      expect(page.all('press').single['up'], isFalse);
      await drag.cancel();
      expect(page.all('press').last['up'], isTrue);
      expect(page.all('press').last['x'], lessThan(0));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
