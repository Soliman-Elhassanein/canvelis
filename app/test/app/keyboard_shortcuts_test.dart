import 'dart:io';

import 'package:canvelis/keyboard_shortcuts.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/performance.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/screens/performance_overlay.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart' show announcements;
import '../support/pump.dart';

String _activatorId(SingleActivator key) =>
  '${key.control}|${key.meta}|${key.alt}|${key.shift}|${key.trigger.keyId}';

Set<String> _listed(List<String> groups, [Map<String, List<StoredKey>> overrides = const {}]) => {
  for (final (group, shortcuts) in AppShortcuts.groupsFor(overrides))
    if (groups.contains(group))
      for (final shortcut in shortcuts)
        for (final key in shortcut.keys) _activatorId(key),
};

List<String> _boundKeys(WidgetTester tester, Finder screen) => [
  for (final shortcuts in tester.widgetList<CallbackShortcuts>(find.descendant(of: screen, matching: find.bySubtype<CallbackShortcuts>())))
    for (final activator in shortcuts.bindings.keys) _activatorId(activator as SingleActivator),
];

Set<String> _bound(WidgetTester tester, Finder screen) => _boundKeys(tester, screen).toSet();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  const canvasSize = Size(1440, 900);
  const canvasSettings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

  Future<void> onLinux(Future<void> Function() body) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await body();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  Future<void> openCanvas(WidgetTester tester, {Size size = canvasSize, DeviceSettings settings = canvasSettings}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false,
      settings: settings,
      onUpdateSettings: (next) async => next,
    )));
    await tester.pump();
  }

  Future<void> draw(WidgetTester tester, List<Offset> points) async {
    final gesture = await tester.startGesture(points.first, kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (final p in points.skip(1)) {
      await gesture.moveTo(p);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
  }

  List<(int, bool)> committedRuns() {
    core.invalidateTiles();
    final frame = core.frame(width: canvasSize.width, height: canvasSize.height, frameIntervalUs: BigInt.from(16_667));
    return [
      for (final tile in frame.tiles)
        for (final run in tile.changedStyles ?? const <Never>[]) (run.color, run.isHighlighter),
    ];
  }

  core.Tool activeTool(WidgetTester tester) => tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;

  Future<void> openKeyboardPage(WidgetTester tester, Future<DeviceSettings> Function(DeviceSettings) onSave,
      {DeviceSettings settings = const DeviceSettings()}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SettingsSheetContent(
      initialSettings: settings,
      viewportWidth: 1440,
      onSettingsChanged: onSave,
      onPickFolder: () async => null,
      onClose: () {},
    ))));
    await tester.tap(find.byKey(const ValueKey('settings-tab-keyboard')));
    await tester.pumpAndSettle();
  }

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

  testWidgets('F8 toggles only the overlay and yields to a stored binding', (tester) async {
    await openCanvas(tester, settings: canvasSettings.copyWith(performance: const PerformanceOptions(metrics: {})));
    expect(find.byType(InkOverlay), findsNothing);
    for (final visible in [true, false]) {
      await tester.sendKeyEvent(LogicalKeyboardKey.f8);
      await tester.pump();
      await tester.pump();
      expect(find.byType(InkOverlay), visible ? findsOneWidget : findsNothing);
      expect(find.textContaining('FPS  '), visible ? findsOneWidget : findsNothing);
    }
    final overrides = {'pen': [StoredKey(keyId: LogicalKeyboardKey.f8.keyId)]};
    expect(AppShortcuts.effective(AppShortcuts.performance, overrides).keys, isEmpty);
  });

  test('resize shortcuts are listed with distinct defaults', () {
    final selection = AppShortcuts.groups.singleWhere((group) => group.$1 == 'Selection').$2;
    expect(selection, containsAll([AppShortcuts.resize, AppShortcuts.resizeFar]));
    expect(AppShortcuts.display(AppShortcuts.resize, apple: false), [['['], [']']]);
    expect(AppShortcuts.display(AppShortcuts.resizeFar, apple: false), [['Shift', '['], ['Shift', ']']]);
    final canvasKeys = [
      for (final (group, shortcuts) in AppShortcuts.groups)
        if (group != 'Desk')
          for (final shortcut in shortcuts)
            for (final key in shortcut.keys) _activatorId(key),
    ];
    for (final shortcut in [AppShortcuts.resize, AppShortcuts.resizeFar]) {
      for (final key in shortcut.keys) {
        expect(canvasKeys.where((candidate) => candidate == _activatorId(key)), hasLength(1));
      }
    }
  });

  testWidgets('the four layer keys move ink and stay silent without room', (tester) => onLinux(() async {
    final spoken = announcements(tester);
    await openCanvas(tester);
    Future<void> step(bool up, {bool end = false}) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      if (end) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(up ? LogicalKeyboardKey.bracketRight : LogicalKeyboardKey.bracketLeft);
      if (end) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    await step(false);
    expect(spoken, isEmpty);
    await draw(tester, const [Offset(720, 330), Offset(720, 570)]);
    await draw(tester, const [Offset(650, 450), Offset(790, 450)]);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.pump();
    await tester.tapAt(const Offset(680, 450));
    await tester.pump();
    expect(core.selectionCount(), 1);
    spoken.clear();
    await step(true);
    await step(true, end: true);
    expect(spoken, isEmpty);
    await step(false);
    expect(core.selectionLayerRoom().below, isFalse);
    await step(false);
    await step(false, end: true);
    await step(true);
    await step(false, end: true);
    await step(true, end: true);
    expect(core.selectionLayerRoom().above, isFalse);
    expect(spoken, [
      '1 stroke moved down: at the bottom.',
      '1 stroke moved up: on top.',
      '1 stroke moved to bottom: at the bottom.',
      '1 stroke moved to top: on top.',
    ]);
  }));

  testWidgets('bracket and Shift-bracket resize a pinned image, and arrows nudge it', (tester) => onLinux(() async {
    await openCanvas(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    final png = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
    final ticket = core.beginAddImages(at: null);
    final intake = await tester.runAsync(() => core.intakeBytes(bytes: png, budgetLeft: core.addBudget(ticket: ticket)));
    final id = core.addImages(ticket: ticket, items: [intake!.item!]).added.single;
    core.selectEmbeds(ids: [id]);
    await tester.pump();

    List<double> rect() => core.frame(width: canvasSize.width, height: canvasSize.height,
      frameIntervalUs: BigInt.zero).pinnedEmbeds.single.rect;
    final original = rect();
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
    expect(rect()[2], closeTo(original[2] + 1, 0.001));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.bracketLeft);
    expect(rect()[2], closeTo(original[2] - 9, 0.001));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(rect()[0], closeTo(original[0] + 1, 0.001));
    expect(rect()[1], closeTo(original[1] + 10, 0.001));
    core.undo();
    expect(rect()[0], closeTo(original[0], 0.001));
    expect(rect()[1], closeTo(original[1] + 10, 0.001));
    await tester.pumpWidget(const SizedBox.shrink());
  }));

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

  testWidgets('the canvas binds the user\'s own keys once remapped', (tester) async {
    final overrides = <String, List<StoredKey>>{
      'undo': [StoredKey(keyId: LogicalKeyboardKey.keyB.keyId, control: true)],
      'pen': [
        StoredKey(keyId: LogicalKeyboardKey.keyP.keyId),
        StoredKey(keyId: LogicalKeyboardKey.f2.keyId),
      ],
      'nudge': [
        StoredKey(keyId: LogicalKeyboardKey.keyA.keyId),
        StoredKey(keyId: LogicalKeyboardKey.arrowRight.keyId),
        StoredKey(keyId: LogicalKeyboardKey.arrowUp.keyId),
        StoredKey(keyId: LogicalKeyboardKey.arrowDown.keyId),
      ],
    };
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false,
      settings: DeviceSettings(penPopupShown: true, shortcutOverrides: overrides),
      onUpdateSettings: (next) async => next,
    )));
    await tester.pump();
    final bound = _bound(tester, find.byType(CanvasScreen));
    expect(bound, _listed(['Anywhere', 'Canvas', 'Selection'], overrides));
    expect(bound.contains(_activatorId(const SingleActivator(LogicalKeyboardKey.keyZ, control: true))), isFalse,
      reason: 'the default Ctrl+Z is gone once Undo is remapped');
  });

  testWidgets('More keeps header actions only when they do not fit and follows shortcut changes', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    Future<void> show(List<StoredKey> keys) async {
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: CanvasScreen(
        inkLayer: false,
        settings: DeviceSettings(penPopupShown: true, shortcutOverrides: {'copyArea': keys}),
        onUpdateSettings: (next) async => next,
      )));
      await tester.pump(const Duration(milliseconds: 300));
    }
    for (final width in [375.0, 820.0, 1280.0]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 800);
      final alt = StoredKey(keyId: LogicalKeyboardKey.keyG.keyId, alt: true);
      await show([alt]);
      await tester.tap(find.byKey(const ValueKey('dock-more-options')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (final action in ['copy-area', 'search-canvas', 'embeds']) {
        expect(find.byKey(ValueKey('dock-$action')), width == 375 ? findsOneWidget : findsNothing);
      }
      if (width != 375) {
        expect(find.byTooltip('Screenshot'), findsOneWidget);
        expect(find.byTooltip('Search this canvas'), findsOneWidget);
        expect(find.byTooltip('Embeds'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        continue;
      }
      final row = find.byKey(const ValueKey('dock-copy-area'));
      expect(tester.getRect(row).right - tester.getRect(find.text('Alt G')).right, closeTo(10, 1));
      await show([alt, StoredKey(keyId: LogicalKeyboardKey.f4.keyId)]);
      expect(find.text('Alt G / F4'), findsOneWidget);
      await show([]);
      expect(find.text('Ctrl Shift C'), findsOneWidget);
      await tester.tap(find.text('Screenshot'));
      await tester.pumpAndSettle();
      expect(find.text('Drag to screenshot'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
    tester.view.reset();
  });

  testWidgets('the Desk binds the user\'s own keys once remapped', (tester) async {
    final overrides = <String, List<StoredKey>>{
      'search': [StoredKey(keyId: LogicalKeyboardKey.keyG.keyId, control: true)],
    };
    final root = Directory.systemTemp.createTempSync('canvelis-keys-');
    addTearDown(() => root.deleteSync(recursive: true));
    Directory('${root.path}/Canvases').createSync();
    final settings = DeviceSettings(canvasFolder: '${root.path}/Canvases', shortcutOverrides: overrides);
    final store = SettingsStore(directory: '${root.path}/settings');
    await tester.runAsync(() => store.save(settings));
    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
      journalDirectory: '${root.path}/journal',
      inkLayer: false,
    ));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    final desk = _bound(tester, find.byType(CanvasesScreen));
    expect(desk, _listed(['Anywhere', 'Desk'], overrides)..removeAll(
      [for (final key in AppShortcuts.effective(AppShortcuts.leaveSearch, overrides).keys) _activatorId(key)]));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('shortcut overrides round-trip through settings json', () {
    final settings = DeviceSettings(shortcutOverrides: {
      'undo': [StoredKey(keyId: LogicalKeyboardKey.keyB.keyId, control: true)],
    });
    final back = DeviceSettings.fromJson(settings.toJson());
    final key = back.shortcutOverrides['undo']!.single.activator!;
    expect(key.trigger, LogicalKeyboardKey.keyB);
    expect(key.control, isTrue);
    final effective = AppShortcuts.effective(AppShortcuts.undo, back.shortcutOverrides).keys;
    expect(effective.single.trigger, LogicalKeyboardKey.keyB);
    expect(effective.single.control, isTrue);
    expect(AppShortcuts.effective(AppShortcuts.undo, {'undo': const <StoredKey>[]}).keys,
      AppShortcuts.undo.keys, reason: 'an empty override list falls back to the defaults');
    expect(AppShortcuts.effective(AppShortcuts.undo, {'nonsense': const [StoredKey(keyId: 66)]}).keys,
      AppShortcuts.undo.keys, reason: 'an unknown id changes nothing');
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
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    final desk = find.byType(CanvasesScreen);
    expect(_bound(tester, desk), _listed(['Anywhere', 'Desk'])
        ..removeAll([for (final key in AppShortcuts.leaveSearch.keys) _activatorId(key)]),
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

  testWidgets('Ctrl+Z undoes the last stroke and Ctrl+Shift+Z redoes it', (tester) => onLinux(() async {
    await openCanvas(tester);
    await draw(tester, const [Offset(600, 450), Offset(700, 450), Offset(800, 450)]);
    expect(core.canUndo(), isTrue, reason: 'the drawn stroke is on the undo stack');
    expect(committedRuns(), isNotEmpty);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(core.canUndo(), isFalse);
    expect(core.canRedo(), isTrue);
    expect(committedRuns(), isEmpty, reason: 'the stroke is gone');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(core.canRedo(), isFalse);
    expect(committedRuns(), isNotEmpty, reason: 'the stroke is back');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('P, E and S switch tools, and the key of the tool in use opens nothing', (tester) => onLinux(() async {
    await openCanvas(tester);
    expect(activeTool(tester), core.Tool.draw, reason: 'the pen is the default tool');

    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await tester.pump();
    expect(activeTool(tester), core.Tool.erasePart, reason: 'E picks the eraser in its saved part mode');

    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.pump();
    expect(activeTool(tester), core.Tool.select);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pump();
    expect(activeTool(tester), core.Tool.draw);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pump();
    expect(activeTool(tester), core.Tool.draw);
    expect(find.byType(DrawingStylePopover), findsNothing,
      reason: 'pressing the key of the tool already in use never toggles its controls');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  String handTooltip(WidgetTester tester) {
    String text(Tooltip tip) => tip.message ?? tip.richMessage!.toPlainText(includeSemanticsLabels: false);
    return text(tester.widget<Tooltip>(find.byWidgetPredicate((widget) => widget is Tooltip && text(widget).startsWith('Hand'))));
  }

  testWidgets('H selects Hand and the next drag pans without ink', (tester) async {
    final desktop = defaultTargetPlatform == TargetPlatform.linux;
    await openCanvas(tester, size: desktop ? canvasSize : const Size(820, 1180));
    CanvasDock dock() => tester.widget<CanvasDock>(find.byType(CanvasDock));
    expect(dock().selectedTool, core.Tool.draw);
    expect(dock().handSelected, isFalse);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(dock().handSelected, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
    await tester.pump();
    expect(dock().handSelected, isTrue);
    expect(handTooltip(tester), 'Hand (H)');
    final before = core.navigationRevision();
    await draw(tester, const [Offset(400, 400), Offset(440, 420), Offset(480, 440)]);
    expect(core.navigationRevision(), isNot(before));
    expect(core.canUndo(), isFalse);
    expect(committedRuns(), isEmpty);
    expect(dock().handSelected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pump();
    expect(dock().handSelected, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('H ends an active Laser stroke before the next Hand drag', (tester) async {
    await openCanvas(tester, size: const Size(1280, 900));
    CanvasDock dock() => tester.widget<CanvasDock>(find.byType(CanvasDock));
    await tester.tap(find.byTooltip('Laser'));
    await tester.pump();
    expect(dock().laserSelected, isTrue);
    expect(dock().handSelected, isFalse);
    final pen = await tester.startGesture(const Offset(400, 400), kind: PointerDeviceKind.stylus);
    await tester.pump(const Duration(milliseconds: 600));
    await pen.moveBy(const Offset(40, 0));
    await tester.pump();
    final before = core.navigationRevision();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
    await tester.pump();
    expect(dock().laserSelected, isFalse);
    expect(dock().handSelected, isTrue);
    await pen.moveBy(const Offset(40, 0));
    await pen.up();
    await tester.pump();
    expect(core.navigationRevision(), before);
    await draw(tester, const [Offset(400, 400), Offset(440, 420), Offset(480, 440)]);
    expect(core.navigationRevision(), isNot(before));
    expect(core.canUndo(), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the compact Hand tooltip shows H and the shortcut updates Tools', (tester) async {
    await openCanvas(tester, size: const Size(375, 812), settings: canvasSettings.copyWith(compact: true));
    await tester.tap(find.byTooltip('Tools, Pen'));
    await tester.pump();
    expect(handTooltip(tester), 'Hand (H)');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
    await tester.pump();
    expect(find.byTooltip('Tools, Hand'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> pressChord(WidgetTester tester, LogicalKeyboardKey modifier, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(modifier);
    await tester.pump();
  }

  Future<void> changeKey(WidgetTester tester, String label) async {
    final change = find.byTooltip('Change the $label key').first;
    await tester.ensureVisible(change);
    await tester.pump();
    await tester.tap(change);
    await tester.pump();
  }

  for (final (name, modifier, chord) in const [
    ('Ctrl+F', LogicalKeyboardKey.controlLeft, SingleActivator(LogicalKeyboardKey.keyF, control: true)),
    ('Meta+F', LogicalKeyboardKey.metaLeft, SingleActivator(LogicalKeyboardKey.keyF, meta: true)),
  ]) {
    Future<void> swapWithSearch(WidgetTester tester, DeviceSettings initial) async {
      late DeviceSettings saved;
      await openKeyboardPage(tester, (next) async => saved = next, settings: initial);
      await changeKey(tester, 'Hand');
      await pressChord(tester, modifier, LogicalKeyboardKey.keyF);
      final swap = find.text('Swap keys');
      await tester.ensureVisible(swap);
      await tester.pump();
      await tester.tap(swap);
      await tester.pump();
      await openCanvas(tester, settings: saved);
      final bound = _boundKeys(tester, find.byType(CanvasScreen));
      for (final key in [...AppShortcuts.searchPdf.keys, const SingleActivator(LogicalKeyboardKey.keyH)]) {
        expect(bound.where((id) => id == _activatorId(key)), hasLength(1), reason: _activatorId(key));
      }
      expect(saved.shortcutOverrides.keys, unorderedEquals(['hand', 'searchPdf']));
      expect(_listed(['Desk'], saved.shortcutOverrides), _listed(['Desk']));
      expect(_activatorId(saved.shortcutOverrides['hand']!.single.activator!), _activatorId(chord));
      await pressChord(tester, modifier, LogicalKeyboardKey.keyF);
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    }

    testWidgets('Hand swaps $name with canvas search and leaves Desk unchanged', (tester) =>
        swapWithSearch(tester, const DeviceSettings()));

    testWidgets('Hand swaps $name once with an unresolved canvas search override', (tester) async {
      const stale = DeviceSettings(shortcutOverrides: {'searchPdf': [StoredKey.none()]});
      final initial = DeviceSettings.fromJson(stale.toJson());
      expect(initial.shortcutOverrides['searchPdf']!.single.activator, isNull);
      await swapWithSearch(tester, initial);
    });
  }

  testWidgets('editing a partially resolved Hand binding keeps its other key until reset', (tester) async {
    late DeviceSettings saved;
    await openKeyboardPage(tester, (next) async => saved = next, settings: DeviceSettings(shortcutOverrides: {
      'hand': [
        const StoredKey.none(),
        StoredKey(keyId: LogicalKeyboardKey.keyG.keyId),
        StoredKey(keyId: LogicalKeyboardKey.keyJ.keyId),
      ],
    }));
    await changeKey(tester, 'Hand');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.pump();
    expect(saved.shortcutOverrides['hand']!.map((key) => key.keyId),
        [LogicalKeyboardKey.keyB.keyId, LogicalKeyboardKey.keyJ.keyId]);
    final reset = find.text('Restore all defaults');
    await tester.ensureVisible(reset);
    await tester.pump();
    await tester.tap(reset);
    await tester.pump();
    expect(saved.shortcutOverrides, isEmpty);
    expect(find.bySemanticsLabel('Hand: H'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (label, key) in const [
    ('Open the command bar', LogicalKeyboardKey.keyF),
    ('Search this canvas or PDF', LogicalKeyboardKey.keyK),
  ]) {
    testWidgets('$label cannot swap a shared search key into Anywhere', (tester) async {
      await openKeyboardPage(tester, (next) async => fail('ambiguous swap saved'));
      await changeKey(tester, label);
      await pressChord(tester, LogicalKeyboardKey.controlLeft, key);
      expect(find.text('Swap keys'), findsNothing);
      expect(find.text('Pick another key'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Hand can be assigned without reclaiming an existing H binding', (tester) async {
    late DeviceSettings saved;
    await openKeyboardPage(tester, (next) async => saved = next, settings: DeviceSettings(shortcutOverrides: {
      'eraser': [StoredKey(keyId: LogicalKeyboardKey.keyH.keyId)],
    }));
    final add = find.byTooltip('Add a key for Hand');
    await tester.ensureVisible(add);
    await tester.tap(add);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyG);
    await tester.pump();
    expect(saved.shortcutOverrides['hand']!.single.keyId, LogicalKeyboardKey.keyG.keyId);
    expect(saved.shortcutOverrides['eraser']!.single.keyId, LogicalKeyboardKey.keyH.keyId);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Hand respects an existing H binding and shows its remapped key', (tester) async {
    final overrides = {
      'eraser': [StoredKey(keyId: LogicalKeyboardKey.keyH.keyId)],
    };
    await openCanvas(tester, settings: canvasSettings.copyWith(shortcutOverrides: overrides));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
    await tester.pump();
    expect(activeTool(tester), core.Tool.erasePart);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isFalse);
    expect(handTooltip(tester), 'Hand');
    await openCanvas(tester, settings: canvasSettings.copyWith(shortcutOverrides: {
      ...overrides,
      'hand': [StoredKey(keyId: LogicalKeyboardKey.keyG.keyId)],
    }));
    expect(handTooltip(tester), 'Hand (G)');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyG);
    await tester.pump();
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('while a text field has focus, tool keys and Ctrl+Z leave the canvas alone', (tester) => onLinux(() async {
    await openCanvas(tester);
    await draw(tester, const [Offset(600, 450), Offset(700, 450), Offset(800, 450)]);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('add-color')));
    await tester.pump();
    final hex = find.byKey(const ValueKey('color-picker-hex'));
    await tester.tap(hex);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>(), isNotNull,
      reason: 'the hex field has focus');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.text('Drag to screenshot'), findsNothing);
    expect(find.byKey(const ValueKey('color-picker')), findsOneWidget);

    for (final key in const [LogicalKeyboardKey.keyE, LogicalKeyboardKey.keyP, LogicalKeyboardKey.keyS,
        LogicalKeyboardKey.keyH, LogicalKeyboardKey.bracketLeft]) {
      expect(await tester.sendKeyEvent(key), isFalse, reason: '${key.keyLabel} must reach the text field');
    }
    await tester.pump();
    expect(activeTool(tester), core.Tool.draw, reason: 'E types into the field instead of picking the eraser');
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isFalse);
    expect(find.byKey(const ValueKey('color-picker')), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(committedRuns(), isNotEmpty, reason: 'Ctrl+Z stays the field\'s own text undo and does not undo the stroke');
    expect(find.byKey(const ValueKey('color-picker')), findsOneWidget,
      reason: 'the canvas undo would have closed the picker');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('recording a new key on the Keyboard page saves it and shows it', (tester) async {
    late DeviceSettings saved;
    await openKeyboardPage(tester, (next) async => saved = next);
    await tester.tap(find.byTooltip('Change the Undo key').first);
    await tester.pump();
    expect(find.text('Press the keys…'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('^Undo: Ctrl plus B')), findsOneWidget);
    final stored = saved.shortcutOverrides['undo']!;
    expect(stored.length, 2, reason: 'the ⌘Z twin stays as the second key');
    expect(stored.first.activator!.trigger, LogicalKeyboardKey.keyB);
    expect(stored.first.activator!.control, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a conflicting key trades places, and Esc cancels', (tester) async {
    late DeviceSettings saved;
    await openKeyboardPage(tester, (next) async => saved = next);
    await tester.tap(find.byTooltip('Change the Undo key').first);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyD);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.textContaining('already used by Duplicate.'), findsOneWidget);
    await tester.tap(find.text('Swap keys'));
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('^Undo: Ctrl plus D')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^Duplicate: Ctrl plus Z')), findsOneWidget);
    expect(saved.shortcutOverrides['duplicate']!.single.activator!.trigger, LogicalKeyboardKey.keyZ);

    await tester.tap(find.byTooltip('Change the Redo key').first);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text('Press the keys…'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('+ Add gives an action a second key, and Restore all defaults clears every change', (tester) async {
    late DeviceSettings saved;
    await openKeyboardPage(tester, (next) async => saved = next);
    await tester.tap(find.byTooltip('Add a second key for Pen'));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('^Pen: P or F2')), findsOneWidget);
    expect(find.byTooltip('Add a second key for Pen'), findsNothing, reason: 'two keys is the limit');
    await tester.ensureVisible(find.text('Restore all defaults'));
    await tester.tap(find.text('Restore all defaults'));
    await tester.pump();
    expect(saved.shortcutOverrides, isEmpty);
    expect(find.bySemanticsLabel(RegExp('^Pen: P')), findsOneWidget);
    expect(tester.widget<OutlinedButton>(find.widgetWithText(OutlinedButton, 'Restore all defaults')).onPressed,
      isNull, reason: 'the button rests once nothing is changed');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
