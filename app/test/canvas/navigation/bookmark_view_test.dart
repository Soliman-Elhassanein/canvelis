import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart' show frames, keep, loadTextFonts, openCanvas;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);
  setUpAll(() async {
    await loadTextFonts();
    await (FontLoader('InstrumentSerif')..addFont(rootBundle.load('assets/fonts/InstrumentSerif-Regular.ttf'))).load();
    await (FontLoader('Roboto')..addFont(rootBundle.load('assets/fonts/InstrumentSans-SemiBold.ttf'))).load();
  });

  testWidgets('the command saves immediately with the first free bookmark number', (tester) async {
    await openCanvas(tester);
    expect(core.saveBookmark(name: 'BOOKMARK 1'), isNull);
    expect(core.saveBookmark(name: 'Bookmark 3'), isNull);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await frames(tester);
    await tester.enterText(find.byType(TextField), 'bookmark this view');
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('command-result-0')));
    await frames(tester);
    expect(core.bookmarks().map((b) => b.name), ['BOOKMARK 1', 'Bookmark 3', 'Bookmark 2']);
    expect(find.text('Bookmark 2 saved'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final (width, kind) in [
    (375, PointerDeviceKind.touch),
    (820, PointerDeviceKind.stylus),
    (1280, PointerDeviceKind.mouse),
  ]) {
    testWidgets('one press bookmarks the pre-panel view at $width by $kind', (tester) async {
      await openCanvas(tester, size: Size(width.toDouble(), 800),
          settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}));
      core.zoomAt(x: 160, y: 400, factor: 2);
      core.pan(dx: 120, dy: -70);
      final zoom = core.zoomGauge().currentLog10;
      expect(core.saveBookmark(name: 'Amplitude'), isNull);
      await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
      await frames(tester);
      final add = find.byTooltip('Bookmark this view');
      expect(tester.getCenter(add).dy, tester.getCenter(find.byTooltip('Close')).dy);
      expect(tester.getCenter(add).dx, lessThan(tester.getCenter(find.byTooltip('Close')).dx));
      await tester.tap(add, kind: kind);
      await frames(tester);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Bookmark 1'), findsOneWidget);
      expect(core.bookmarks().map((b) => b.name), ['Amplitude', 'Bookmark 1']);
      await keep(tester, 'bookmarks-$width');
      core.pan(dx: 220, dy: 80);
      core.zoomAt(x: 120, y: 180, factor: 3);
      expect(core.zoomGauge().currentLog10, isNot(zoom));
      await tester.ensureVisible(find.text('Bookmark 1'));
      await frames(tester);
      await tester.tap(find.text('Bookmark 1'));
      await frames(tester);
      expect(core.zoomGauge().currentLog10, zoom);
      final map = core.minimapUpdate(aspect: 1.4, knownInkRev: BigInt.zero).snapshot!;
      expect(map.pins, hasLength(2));
      for (final pin in map.pins) {
        expect(pin.nx, closeTo((map.vpLeft + map.vpRight) / 2, 1e-6));
        expect(pin.ny, closeTo((map.vpTop + map.vpBottom) / 2, 1e-6));
      }
      expect(core.zoomGauge().bookmarkLog10, hasLength(2));
      await tester.pumpWidget(const SizedBox());
    });
  }
}
