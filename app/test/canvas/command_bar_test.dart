import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/kit/menus.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/command_bar.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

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

  testWidgets('canvas search selects the unsaved text range after a bookmark', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero);
    core.saveBookmark(name: 'Orbit start');
    core.startText(x: 120, y: 100);
    core.addStyledText(text: 'An orbit', color: 0xff000000, size: 20, wrap: 0, width: 200, height: 40);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(inkLayer: false, settings: DeviceSettings(penPopupShown: true)),
    ));
    await tester.pump();
    await _ctrl(tester, LogicalKeyboardKey.keyF);
    expect(find.text('COMMANDS'), findsNothing);
    await tester.enterText(find.byType(TextField), 'orbit');
    await tester.pump(const Duration(milliseconds: 260));
    await pumpUntilFound(tester, find.text('Text box'));
    expect(find.text('Bookmark'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    final controller = tester.widget<EditableText>(find.byType(EditableText)).controller;
    expect(controller.selection.textInside(controller.text), 'orbit');
    await tester.pumpWidget(const SizedBox());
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
      await pumpUntilFound(tester, find.text('Physics'));

      await _ctrl(tester, LogicalKeyboardKey.keyK);
      expect(find.byKey(const ValueKey('command-bar')), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'lect');
      await pumpUntilFound(tester, find.text('Lecture 4'));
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
  testWidgets('library ignores late batches and persists disabled kinds', (tester) async {
    final streams = <String, StreamController<List<LibraryHit>>>{};
    var settings = const DeviceSettings();
    String? picked;
    await tester.pumpWidget(
      MaterialApp(
        theme: CanvelisTheme.light(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showCommandBar(
              context: context,
              items: const [],
              search: (term, kinds, wanted) => (streams[term] = StreamController<List<LibraryHit>>()).stream,
              change: (excluded) => settings = settings.copyWith(excludedSearchKinds: excluded),
              open: (hit) => picked = hit.source,
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.tap(find.byTooltip('Search filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(KitMenuItem<SearchKind>, 'Include bookmarks'));
    await tester.pumpAndSettle();
    expect(DeviceSettings.fromJson(settings.toJson()).excludedSearchKinds, {'bookmark'});
    for (final term in ['old', 'new']) {
      await tester.enterText(find.byType(TextField), term);
      await tester.pump();
    }
    for (final term in ['new', 'old']) {
      streams[term]!.add([
        LibraryHit(
          SearchMatch(name: term, path: term, relativeParent: '', isFolder: false, modified: DateTime(2026)),
          SearchKind.canvas,
          term,
          0,
          3,
        ),
      ]);
      await tester.pump();
      unawaited(streams[term]!.close());
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(picked, 'new');
  });

  testWidgets('arrow up wraps through a long list to the last library hit', (tester) async {
    String? picked;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Builder(builder: (context) => TextButton(
        onPressed: () => showCommandBar(
          context: context,
          items: const [],
          search: (term, kinds, wanted) => Stream.value([
            for (var i = 0; i < 100; i++)
              LibraryHit(SearchMatch(name: 'Note $i', path: '$i', relativeParent: '', isFolder: false,
                modified: DateTime(2026)), SearchKind.canvas, 'Note $i', 0, 4),
          ]),
          open: (hit) => picked = hit.source,
        ),
        child: const Text('Open'),
      )),
    ));
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'note');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(find.text('Note 99').hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(picked, 'Note 99');
  });
}
