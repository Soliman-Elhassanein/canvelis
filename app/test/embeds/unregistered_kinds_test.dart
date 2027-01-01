import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/floating_embeds.dart' as fixture;
import '../support/pills.dart';
import '../support/pump.dart';

core.EmbedFrame _card(WidgetTester tester, int id) {
  final size = tester.view.physicalSize / tester.view.devicePixelRatio;
  return core
      .frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero)
      .pinned
      .singleWhere((embed) => embed.id == id);
}

Future<(Rect, Rect)> _pullRight(WidgetTester tester, int id, Offset by) async {
  final before = _card(tester, id).pictureRect;
  final gesture = await tester.startGesture(before.bottomRight, kind: PointerDeviceKind.mouse);
  await gesture.moveBy(by / 2);
  await gesture.moveBy(by / 2);
  await gesture.up();
  await settle(tester);
  return (before, _card(tester, id).pictureRect);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  testWidgets('a recorder scales from the right corner, and minimizes but never floats', (tester) => fixture.onLinux(() async {
    await fixture.openCanvas(tester);
    final id = core.addRecorder()!;
    coreChanged(tester);
    await settle(tester);
    await openPill(tester, id);
    expect(pillButton(id, 'Float on screen'), findsNothing);
    expect(tester.widgetList<EmbedCornerMark>(find.byType(EmbedCornerMark)).map((mark) => mark.proportional), [true, true]);
    final (before, after) = await _pullRight(tester, id, const Offset(40, 0));
    expect(after.width, greaterThan(before.width));
    expect(after.size.aspectRatio, closeTo(before.size.aspectRatio, 1e-6));
    await openSettings(tester, id);
    expect(find.text('Float on screen'), findsNothing);
    expect(find.byTooltip('Minimize to Embeds'), findsOneWidget);
  }));

  testWidgets('a picture stretches freely from the right corner, and floats and minimizes', (tester) => fixture.onLinux(() async {
    await fixture.openCanvas(tester);
    final id = await fixture.addImage(tester);
    await openPill(tester, id);
    expect(pillButton(id, 'Float on screen'), findsOneWidget);
    expect(tester.widgetList<EmbedCornerMark>(find.byType(EmbedCornerMark)).map((mark) => mark.proportional), [false, false]);
    final (before, after) = await _pullRight(tester, id, const Offset(30, 0));
    expect(after.width, closeTo(before.width + 30, 1e-6));
    expect(after.height, closeTo(before.height, 1e-6));
    await openSettings(tester, id);
    expect(find.byTooltip('Minimize to Embeds'), findsOneWidget);
  }));
}
