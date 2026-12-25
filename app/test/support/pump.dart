import 'package:canvelis/theme/zoom_route.dart';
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
  await pumpUntil(tester, () => finder.evaluate().isNotEmpty, waitingFor: '$finder');
  await tester.pump(ZoomSwitcher.duration + const Duration(milliseconds: 20));
}

Future<void> pumpUntilGone(WidgetTester tester, Finder finder) =>
    pumpUntil(tester, () => finder.evaluate().isEmpty, waitingFor: '$finder to go');

Future<void> pumpUntilExportReady(WidgetTester tester) => pumpUntil(
  tester,
  () => tester.widget<FilledButton>(find.byKey(const ValueKey('export-button'))).onPressed != null,
  waitingFor: 'the Export button',
);
