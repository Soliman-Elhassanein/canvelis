import 'dart:io';

import 'package:canvelis/keyboard_shortcuts.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Set<SingleActivator> _listed(List<String> groups) => {
  for (final (group, shortcuts) in AppShortcuts.groups)
    if (groups.contains(group))
      for (final shortcut in shortcuts) ...shortcut.keys,
};

Set<ShortcutActivator> _bound(WidgetTester tester, Finder screen) => {
  for (final shortcuts in tester.widgetList<CallbackShortcuts>(find.descendant(of: screen, matching: find.byType(CallbackShortcuts))))
    ...shortcuts.bindings.keys,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('keys show as Ctrl or ⌘, and the four arrows as Arrow keys', () {
    expect(AppShortcuts.display(AppShortcuts.commandBar, apple: false), [['Ctrl', 'K']]);
    expect(AppShortcuts.display(AppShortcuts.commandBar, apple: true), [['⌘', 'K']]);
    expect(AppShortcuts.display(AppShortcuts.copy, apple: true), [['Ctrl', 'C']], reason: 'only Ctrl is bound for copy');
    expect(AppShortcuts.display(AppShortcuts.previousView, apple: false), [['Alt', '←']]);
    expect(AppShortcuts.display(AppShortcuts.delete, apple: false), [['Delete'], ['Backspace']]);
    expect(AppShortcuts.display(AppShortcuts.nudge, apple: false), [['Arrow keys']]);
    expect(AppShortcuts.display(AppShortcuts.nudgeFar, apple: false), [['Shift', 'Arrow keys']]);
    expect(AppShortcuts.display(AppShortcuts.nextPage, apple: false), [['Page Down']]);
  });

  testWidgets('the canvas binds exactly the Anywhere, Canvas and Selection shortcuts the page lists', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false,
      settings: const DeviceSettings(penPopupShown: true),
      onUpdateSettings: (next) async => next,
    )));
    await tester.pump();
    expect(_bound(tester, find.byType(CanvasScreen)), _listed(['Anywhere', 'Canvas', 'Selection']));
  });

  testWidgets('the Desk binds exactly the Anywhere and Desk shortcuts the page lists', (tester) async {
    final root = Directory.systemTemp.createTempSync('canvelis-keys-');
    addTearDown(() => root.deleteSync(recursive: true));
    Directory('${root.path}/Canvases').createSync();
    final settings = DeviceSettings(canvasFolder: '${root.path}/Canvases');
    final store = SettingsStore(directory: '${root.path}/settings');
    await tester.runAsync(() => store.save(settings));
    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
      journalDirectory: '${root.path}/journal',
      inkLayer: false,
    ));
    for (var i = 0; i < 40 && find.byType(CanvasesScreen).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    final desk = find.byType(CanvasesScreen);
    expect(_bound(tester, desk), _listed(['Anywhere', 'Desk'])..removeAll(AppShortcuts.leaveSearch.keys),
      reason: 'Esc leaves search only while searching');
    await tester.sendKeyEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 300));
    expect(_bound(tester, desk), _listed(['Anywhere', 'Desk']));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Settings has a Keyboard page listing every group, at phone and desktop sizes', (tester) async {
    final semantics = tester.ensureSemantics();
    for (final size in const [Size(375, 740), Size(1440, 900)]) {
      for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(MaterialApp(theme: theme, home: Scaffold(body: SettingsSheetContent(
          initialSettings: const DeviceSettings(),
          viewportWidth: size.width,
          onSettingsChanged: (s) async => s,
          onPickFolder: () async => null,
          onClose: () {},
        ))));
        await tester.tap(find.byKey(const ValueKey('settings-tab-keyboard')));
        await tester.pumpAndSettle();
        for (final (group, shortcuts) in AppShortcuts.groups) {
          final heading = find.text(group);
          await tester.scrollUntilVisible(heading, 200, scrollable: find.descendant(
            of: find.byKey(const ValueKey('settings-page-keyboard')), matching: find.byType(Scrollable)).first);
          expect(heading, findsWidgets, reason: '$group at $size');
          for (final shortcut in shortcuts) {
            expect(find.bySemanticsLabel(RegExp('^${RegExp.escape(shortcut.label)}: ')), findsOneWidget,
              reason: '${shortcut.label} at $size');
          }
        }
        expect(tester.takeException(), isNull, reason: '$size ${theme.brightness}');
      }
    }
    semantics.dispose();
  });
}
