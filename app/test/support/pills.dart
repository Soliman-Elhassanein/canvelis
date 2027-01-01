import 'package:canvelis/embeds/embed_pill.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Finder pillOf(int id) => find.byKey(ValueKey('embed-pill-$id'));
Finder faceOf(int id) => find.byKey(ValueKey('embed-pill-face-$id'));
Finder gripOf(int id) => find.byKey(ValueKey('embed-grip-$id'));
Finder pillButton(int id, String label) => find.descendant(of: pillOf(id), matching: find.byTooltip(label));

Future<void> settlePill(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 260));
  await tester.pump();
}

Future<void> openPill(WidgetTester tester, int id) async {
  await tester.pump();
  if (gripOf(id).evaluate().isEmpty) await tester.tap(pillOf(id));
  await settlePill(tester);
}

Future<void> openSettings(WidgetTester tester, int id) async {
  await openPill(tester, id);
  await tester.tap(pillButton(id, 'More'));
  await settlePill(tester);
}

Future<void> pillAction(WidgetTester tester, int id, String name) async {
  await openPill(tester, id);
  final button = pillButton(id, name);
  if (button.evaluate().isEmpty) {
    await openSettings(tester, id);
    final icon = find.byTooltip(name);
    await tester.tap(icon.evaluate().isEmpty ? find.text(name).last : icon);
  } else {
    await tester.tap(button);
  }
  await settlePill(tester);
}

Future<void> revealControl(WidgetTester tester, Finder control, {int? id}) async {
  if (control.evaluate().isNotEmpty) return;
  final target = id ?? tester.widgetList<EmbedPill>(find.byType(EmbedPill)).first.id as int;
  await openPill(tester, target);
  if (control.evaluate().isEmpty) await openSettings(tester, target);
}
