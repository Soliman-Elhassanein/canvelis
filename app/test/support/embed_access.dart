import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> press(
  WidgetTester tester,
  LogicalKeyboardKey key, [
  LogicalKeyboardKey? modifier,
]) async {
  if (modifier != null) await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  if (modifier != null) await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

Future<void> command(WidgetTester tester, String text) async {
  await press(tester, LogicalKeyboardKey.keyK, LogicalKeyboardKey.controlLeft);
  await tester.pump(const Duration(milliseconds: 250));
  await tester.enterText(find.byType(TextField), text);
  await tester.pump();
  await press(tester, LogicalKeyboardKey.enter);
  await tester.pump(const Duration(milliseconds: 250));
}

List<String> announcements(WidgetTester tester) {
  final messages = <String>[];
  const channel = MethodChannel('canvelis/accessibility');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    expect(call.method, 'announce');
    messages.add(call.arguments as String);
    return true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return messages;
}
