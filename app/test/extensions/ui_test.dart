import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/panel.dart';
import 'package:canvelis/kit/instant_dropdown.dart';
import 'package:canvelis/screens/canvas_shortcuts.dart';
import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';

const _panel = ExtensionPanel(id: 'study', title: 'Study Tools', controls: [
  ExtensionSelection(),
  ExtensionChoice(label: 'Layout', preference: 'layout', initial: 'vertical',
      options: {'vertical': 'Vertical', 'horizontal': 'Horizontal'}),
  ExtensionButton(label: 'Create Journey map', command: 'journey'),
]);

void main() {
  Future<ExtensionHost> showPackages(WidgetTester tester, Future<String?> Function() pick) async {
    final host = ExtensionHost(runtime: FakeRuntime({'/study': FakePackage()}), store: MemoryExtensionStore());
    addTearDown(host.dispose);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: SettingsSheetContent(
      initialSettings: const DeviceSettings(),
      initialSection: SettingsSection.extensions,
      extensions: host, viewportWidth: 800, onClose: () {}, onSettingsChanged: (value) async => value,
      onPickFolder: pick,
    ))));
    await tester.pumpAndSettle();
    return host;
  }

  testWidgets('iOS never offers the unsupported package folder picker', (tester) async {
    await showPackages(tester, () async => fail('Picker must not open'));
    expect(find.text('Open local package'), findsNothing);
    expect(find.text('Opening package folders is unavailable on this device.'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('folder picker errors can be retried and cancellation makes no changes', (tester) async {
    var count = 0;
    final host = await showPackages(tester, () async => switch (++count) {
      1 => throw PlatformException(code: 'picker_busy'),
      2 => null,
      3 => '/study',
      _ => throw UnimplementedError(),
    });
    Future<void> pick() async {
      await tester.tap(find.text('Open local package'));
      await tester.pumpAndSettle();
    }
    await pick();
    final error = find.text('Could not open the folder picker. Try again.');
    expect(error, findsOneWidget);
    await pick();
    expect(error, findsNothing);
    expect(host.packages, isEmpty);
    await pick();
    expect(host.packages.single.enabled, isFalse);
    await pick();
    expect(find.text('Open local package'), findsNothing);
    expect(find.text('Opening package folders is unavailable on this device.'), findsOneWidget);
    expect(host.packages, hasLength(1));
  });

  testWidgets('holding a reassigned undo key never repeats into the built-in action', (tester) async {
    const undo = SingleActivator(LogicalKeyboardKey.keyZ, control: true);
    var undos = 0;
    var runs = 0;
    Future<void> bind(bool enabled) => tester.pumpWidget(MaterialApp(home: CanvasShortcuts(
      bindings: {undo: () => undos++},
      extensions: {if (enabled) undo: () => runs++},
      areaKeys: const [],
      onAreaKey: () {},
      child: const Focus(autofocus: true, child: SizedBox()),
    )));
    await bind(true);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
    expect((runs, undos), (1, 0));
    await bind(false);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect((runs, undos), (1, 1));
  });

  testWidgets('text input and composition keep extension shortcuts', (tester) async {
    final text = TextEditingController();
    addTearDown(text.dispose);
    var calls = 0;
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CanvasShortcuts(
      bindings: const {}, areaKeys: const [], onAreaKey: () {},
      extensions: {const SingleActivator(LogicalKeyboardKey.f9): () => calls++},
      child: Focus(focusNode: focus, child: TextField(controller: text)),
    ))));
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f9);
    text.value = const TextEditingValue(text: 'abc', composing: TextRange(start: 0, end: 3));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f9);
    expect(calls, 0);
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f9);
    expect(calls, 1);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
      testWidgets('local package, consent, conflicts and panel at $width in ${theme.brightness}', (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 740));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final runtime = FakeRuntime({'/study': FakePackage(contributions: const ExtensionContributions(
          commands: [ExtensionCommand(id: 'journey', title: 'Create Journey map', shortcut: 'p')],
          panels: [_panel],
        ))});
        final host = ExtensionHost(runtime: runtime, store: MemoryExtensionStore());
        addTearDown(host.dispose);
        await tester.pumpWidget(MaterialApp(theme: theme, home: Scaffold(body: SettingsSheetContent(
          initialSettings: const DeviceSettings(),
          extensions: host, viewportWidth: width, onClose: () {}, onSettingsChanged: (value) async => value,
          onPickFolder: () async => '/study',
        ))));
        Future<void> tap(String label) async {
          await tester.ensureVisible(find.text(label).last);
          await tester.tap(find.text(label).last);
          await tester.pumpAndSettle();
        }
        final about = find.byKey(const ValueKey('settings-tab-about'));
        expect(about.hitTestable(), findsOneWidget);
        final extensions = find.byKey(const ValueKey('settings-tab-extensions'));
        if (width == 375) {
          await tester.drag(about, const Offset(0, -260));
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(extensions);
        await tester.pumpAndSettle();
        await tester.tap(extensions);
        await tester.pumpAndSettle();
        await tap('Open local package');
        expect(runtime.instances, isEmpty);
        await tap('Enabled');
        await tap('Deny');
        await tap('Pen');
        final package = host.packages.single;
        expect(package.granted, isEmpty);
        expect(host.shortcuts(const {}), isEmpty);
        expect(host.claims(package, const {}).single.settled, isTrue);
        await tester.pumpWidget(MaterialApp(theme: theme, home: Scaffold(body: ExtensionPanelCard(
          host: host, package: package, panel: _panel, selection: '2 selected', close: () {},
        ))));
        expect(find.text('2 selected'), findsOneWidget);
        await tester.tap(find.byType(InstantDropdown<String>));
        await tester.pumpAndSettle();
        await tap('Horizontal');
        expect(host.chosen(package, _panel.controls[1] as ExtensionChoice), 'horizontal');
        expect(runtime.instances.single.calls, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
