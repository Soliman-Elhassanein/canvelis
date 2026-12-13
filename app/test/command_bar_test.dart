import 'dart:io';

import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/command_bar.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/zoom_route.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

CommandItem _item(String label, CommandKind kind, {List<String> keywords = const [], int? recent}) =>
    CommandItem(kind: kind, label: label, keywords: keywords, recencyIndex: recent, run: () {});

Future<void> _ctrl(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('ranks prefix, then word prefix, then substring, then keyword; groups by kind; recent breaks ties', () {
    final items = [
      _item('Fit page', CommandKind.command),
      _item('Lecture 4 · Waves', CommandKind.canvas, recent: 2),
      _item('Lecture notes', CommandKind.canvas, recent: 0),
      _item('Old lectures', CommandKind.canvas),
      _item('Electronics', CommandKind.canvas),
      _item('Paper: Dotted', CommandKind.command, keywords: ['paper']),
      _item('Lectures', CommandKind.folder),
    ];
    final ranked = rankCommands('lect', items).map((i) => i.label).toList();
    expect(ranked, ['Lecture notes', 'Lecture 4 · Waves', 'Old lectures', 'Electronics', 'Lectures']);
    expect(rankCommands('dotted', items).single.label, 'Paper: Dotted');
    expect(rankCommands('paper', items).single.label, 'Paper: Dotted');
    expect(rankCommands('zzz', items), isEmpty);
    expect(rankCommands('', items).every((i) => i.kind == CommandKind.command), isTrue);
  });

  testWidgets('Ctrl K on a canvas finds and runs commands by keyboard and by click', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(
        inkLayer: false,
        settings: DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
      ),
    ));
    await tester.pump();
    core.zoomAt(x: 720, y: 450, factor: 4);
    await tester.pump();

    await _ctrl(tester, LogicalKeyboardKey.keyK);
    expect(find.byKey(const ValueKey('command-bar')), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'home');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('command-bar')), findsNothing);
    expect(core.zoomReadout(), '1×');

    await _ctrl(tester, LogicalKeyboardKey.keyK);
    await tester.enterText(find.byType(TextField), 'lock');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Zoom locked'), findsOneWidget, reason: 'the second "lock" result is Lock zoom');

    await _ctrl(tester, LogicalKeyboardKey.keyK);
    await tester.enterText(find.byType(TextField), 'minimap');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('command-result-0')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('minimap-card')), findsNothing);
  });

  testWidgets('Ctrl K on the Desk finds canvases; Ctrl F still opens search', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final root = (await tester.runAsync(() => Directory.systemTemp.createTemp('canvelis-cmd-')))!;
    try {
      final folder = Directory('${root.path}/Canvases')..createSync();
      Directory('${folder.path}/Physics').createSync();
      await tester.runAsync(() async {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await File('${folder.path}/Physics/Lecture 4.cnvl')
            .writeAsBytes(await core.saveDocument(canvasId: Uint8List(16)..[0] = 4));
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 900);
      addTearDown(tester.view.reset);
      final settings = DeviceSettings(canvasFolder: folder.path);
      final store = SettingsStore(directory: '${root.path}/settings');
      await tester.pumpWidget(CanvelisApp(
        initialSettings: settings,
        settingsStore: store,
        previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
        journalDirectory: '${root.path}/journal',
        inkLayer: false,
      ));
      for (var i = 0; i < 40 && find.text('Physics').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(ZoomSwitcher.duration);

      await _ctrl(tester, LogicalKeyboardKey.keyK);
      expect(find.byKey(const ValueKey('command-bar')), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'lect');
      for (var i = 0; i < 40 && find.text('Lecture 4').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('Lecture 4'), findsOneWidget);
      expect(find.text('Physics'), findsWidgets, reason: 'shows the folder it lives in');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey('command-bar')), findsNothing);

      await _ctrl(tester, LogicalKeyboardKey.keyF);
      expect(find.byTooltip('Close search'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
      await tester.runAsync(() => root.delete(recursive: true));
    }
  });
}
