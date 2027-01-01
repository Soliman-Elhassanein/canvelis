import 'package:canvelis/theme/zoom_route.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void coreChanged(WidgetTester tester) => tester.binding.handleMetricsChanged();

Future<void> pumpUntil(WidgetTester tester, bool Function() done, {String waitingFor = 'the expected state'}) async {
  for (var i = 0; i < 1000 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(done(), isTrue, reason: 'waited 20 s for $waitingFor');
}

Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
  await pumpUntil(tester, () => finder.evaluate().isNotEmpty, waitingFor: finder.describeMatch(Plurality.many));
  await tester.pump(ZoomSwitcher.duration + const Duration(milliseconds: 20));
}

Future<void> pumpUntilGone(WidgetTester tester, Finder finder) =>
    pumpUntil(tester, () => finder.evaluate().isEmpty, waitingFor: '${finder.describeMatch(Plurality.many)} to go');

T widgetIn<T extends Widget>(WidgetTester tester, Finder owner) =>
    tester.widget<T>(find.descendant(of: owner, matching: find.byType(T)));

Future<void> pumpUntilExportReady(WidgetTester tester) => pumpUntil(
  tester,
  () => widgetIn<FilledButton>(tester, find.byKey(const ValueKey('export-button'))).onPressed != null,
  waitingFor: 'the Export button',
);

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> drawStroke(WidgetTester tester, Offset from, Offset to) async {
  final gesture = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.moveTo(to);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.up();
  await settle(tester);
}

Future<void> tapDockTool(WidgetTester tester, String name) async {
  final tool = find.byTooltip(name);
  await tester.ensureVisible(tool);
  await tester.pump();
  await tester.tap(tool);
}
