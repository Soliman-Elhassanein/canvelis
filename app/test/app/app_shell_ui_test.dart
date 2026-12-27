import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/screens/first_run.dart';
import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/storage_access.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/screens/canvas_dock.dart';

import '../support/pump.dart';
import '../support/settings.dart';

Future<void> _chmod(String path, String mode) async {
  final result = await Process.run('chmod', [mode, path]);
  expect(result.exitCode, 0);
}

Future<void> _onLinux(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

Future<void> _pumpRealIo(WidgetTester tester, [int steps = 4]) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _writeStrokeCanvas(String path, {double xEnd = 600}) async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
  core.pointerDown(id: BigInt.one, x: 180, y: 240, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: xEnd, y: 520, tUs: BigInt.from(1000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
  final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
  await File(path).writeAsBytes(bytes, flush: true);
}

Future<void> _drawOnScreen(
  WidgetTester tester, {
  PointerDeviceKind kind = PointerDeviceKind.mouse,
  Offset from = const Offset(280, 300),
  Offset to = const Offset(310, 340),
  int pointer = 1,
}) async {
  final gesture = await tester.startGesture(from, kind: kind, pointer: pointer);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.moveTo(to);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.up();
  await tester.pump(const Duration(milliseconds: 16));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory folder;
  late Directory backupFolder;
  late Directory outsideFolder;
  late Directory settingsDir;
  late Directory cacheDir;
  late Directory journalDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-shell-ui-');
    folder = Directory('${root.path}/canvases')..createSync();
    backupFolder = Directory('${root.path}/backup')..createSync();
    outsideFolder = Directory('${root.path}/outside')..createSync();
    settingsDir = Directory('${root.path}/settings')..createSync();
    cacheDir = Directory('${root.path}/cache')..createSync();
    journalDir = Directory('${root.path}/journal')..createSync();
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  tearDown(() async {
    if (folder.existsSync()) await _chmod(folder.path, '700');
    if (root.existsSync()) await root.delete(recursive: true);
  });

  CanvelisApp buildApp(
    DeviceSettings initialSettings,
    SettingsStore store, {
    Future<String?> Function()? pickDirectory,
    Future<String?> Function()? pickCanvasFile,
    bool Function(String path)? isFolderReadable,
  }) => CanvelisApp(
    initialSettings: initialSettings,
    settingsStore: store,
    previewCache: PreviewCache(cacheDirectory: cacheDir.path),
    journalDirectory: journalDir.path,
    inkLayer: false,
    pickDirectory: pickDirectory,
    pickCanvasFile: pickCanvasFile,
    isFolderReadable: isFolderReadable,
  );

  testWidgets('first run prompts until picked and shows unavailable folder screen on missing root', (tester) => _onLinux(() async {
    final store = SettingsStore(directory: settingsDir.path);
    String? nextFolder;

    await tester.pumpWidget(buildApp(
      const DeviceSettings(),
      store,
      pickDirectory: () async => nextFolder,
    ));
    await tester.pump();
    expect(find.byType(FirstRunScreen), findsOneWidget);

    await tester.tap(find.byTooltip('Choose canvas folder'));
    await _pumpRealIo(tester);
    expect(find.byType(FirstRunScreen), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    final reloaded = await loadSettings(tester, store);
    await tester.pumpWidget(buildApp(
      reloaded,
      store,
      pickDirectory: () async => folder.path,
    ));
    await tester.pump();
    expect(find.byType(FirstRunScreen), findsOneWidget);

    await tester.tap(find.byTooltip('Choose canvas folder'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    expect(find.byType(CanvasesScreen), findsOneWidget);
    final saved = await loadSettings(tester, store);
    expect(saved.canvasFolder, folder.path);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => folder.delete(recursive: true));
    await tester.pumpWidget(buildApp(
      saved,
      store,
      pickDirectory: () async => backupFolder.path,
    ));
    await tester.pump();
    expect(find.byType(FolderUnavailableScreen), findsOneWidget);
    expect(find.text(folder.path), findsOneWidget);

    await tester.tap(find.text('Choose another folder'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    expect(find.byType(CanvasesScreen), findsOneWidget);
    expect((await loadSettings(tester, store)).canvasFolder, backupFolder.path);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  void mockStorageAccess(WidgetTester tester, Future<Object?> Function(MethodCall call) handler) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storageAccessChannel, handler);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storageAccessChannel, null));
  }

  testWidgets('choosing a folder that cannot be saved in is refused with the reason', (tester) => _onLinux(() async {
    final store = SettingsStore(directory: settingsDir.path);
    await tester.runAsync(() => _chmod(folder.path, '500'));
    await tester.pumpWidget(buildApp(const DeviceSettings(), store, pickDirectory: () async => folder.path));
    await tester.pump();

    await tester.tap(find.byTooltip('Choose canvas folder'));
    await pumpUntilFound(tester, find.text(CanvasFolder.cannotSaveMessage));

    expect(find.byType(FirstRunScreen), findsOneWidget);
    expect((await loadSettings(tester, store)).canvasFolder, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('choosing a folder asks for file access first, and Not now still opens the picker', (tester) => _onLinux(() async {
    final store = SettingsStore(directory: settingsDir.path);
    final calls = <String>[];
    mockStorageAccess(tester, (call) async {
      calls.add(call.method);
      return false;
    });
    await tester.pumpWidget(buildApp(const DeviceSettings(), store, pickDirectory: () async {
      calls.add('pick');
      return null;
    }));
    await tester.pump();

    await tester.tap(find.byTooltip('Choose canvas folder'));
    await pumpUntilFound(tester, find.text('Continue'));
    expect(calls, ['hasAccess']);
    await tester.tap(find.text('Continue'));
    await pumpUntil(tester, () => calls.contains('pick'));
    expect(calls, ['hasAccess', 'requestAccess', 'pick']);

    calls.clear();
    await pumpUntilGone(tester, find.text('Not now'));
    await tester.tap(find.byTooltip('Choose canvas folder'));
    await pumpUntilFound(tester, find.text('Not now'));
    await tester.tap(find.text('Not now'));
    await pumpUntil(tester, () => calls.contains('pick'));
    expect(calls, ['hasAccess', 'pick']);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('New canvas in a folder chosen before access was allowed asks for it, then creates the canvas', (tester) => _onLinux(() async {
    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => _chmod(folder.path, '500'));
    mockStorageAccess(tester, (call) async {
      if (call.method == 'requestAccess') Process.runSync('chmod', ['700', folder.path]);
      return false;
    });
    await tester.pumpWidget(buildApp(settings, store));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));

    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.text('Not now'));
    await tester.tap(find.text('Not now'));
    await pumpUntilFound(tester, find.text(CanvasFolder.cannotSaveMessage));
    expect(folder.listSync(), isEmpty);

    await pumpUntilGone(tester, find.byKey(const ValueKey('storage-access-dialog')));
    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.text('Continue'));
    await tester.tap(find.text('Continue'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    expect(folder.listSync().map((file) => file.path), ['${folder.path}/Untitled canvas.cnvl']);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('folders first, previews, error states, New folder, New canvas, Rename, Open file', (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(820, 1180);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(() async {
      Directory('${folder.path}/Physics').createSync();
      await _writeStrokeCanvas('${folder.path}/Physics/Waves.cnvl');
      await _writeStrokeCanvas('${folder.path}/Notes.cnvl');
      File('${folder.path}/Broken.cnvl').writeAsBytesSync(utf8.encode('corrupt'), flush: true);

      final newerBytes = File('${folder.path}/Notes.cnvl').readAsBytesSync();
      newerBytes[4] = 99;
      newerBytes[5] = 0;
      File('${folder.path}/Future.cnvl').writeAsBytesSync(newerBytes, flush: true);

      File('${folder.path}/Secret.cnvl').writeAsBytesSync([1, 2, 3], flush: true);
      await _chmod('${folder.path}/Secret.cnvl', '000');

      await _writeStrokeCanvas('${outsideFolder.path}/External.cnvl', xEnd: 420);
    });

    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => store.save(settings));

    await tester.pumpWidget(buildApp(
      settings,
      store,
      pickCanvasFile: () async => '${outsideFolder.path}/External.cnvl',
    ));
    await pumpUntilFound(tester, find.text('Physics'));
    for (final state in ['Corrupt', "Can't access", 'Newer version']) {
      await pumpUntilFound(tester, find.text(state));
    }

    expect(
      tester.getTopLeft(find.text('Physics')).dy,
      lessThan(tester.getTopLeft(find.text('Notes')).dy),
    );
    expect(find.text('Corrupt'), findsOneWidget);
    expect(find.text("Can't access"), findsOneWidget);
    expect(find.text('Newer version'), findsOneWidget);

    final brokenBefore = File('${folder.path}/Broken.cnvl').readAsBytesSync();
    await tester.ensureVisible(find.text('Broken'));
    await tester.pump();
    await tester.tap(find.text('Broken'));
    await pumpUntilFound(tester, find.text('Corrupt canvas'));
    expect(find.text('Corrupt canvas'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await _pumpRealIo(tester);
    expect(File('${folder.path}/Broken.cnvl').readAsBytesSync(), brokenBefore);

    await tester.drag(find.byKey(const ValueKey('desk')), const Offset(0, 1100));
    await tester.pump();
    await tester.tap(find.byTooltip('New folder'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.enterText(find.byType(TextField), 'Chemistry');
    await tester.tap(find.text('Create'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Chemistry'));
    expect(Directory('${folder.path}/Chemistry').existsSync(), isTrue);

    expect(find.byTooltip('Back'), findsNothing);

    await tester.tap(find.text('Physics'));
    await pumpUntilFound(tester, find.text('Waves'));
    expect(find.byTooltip('Back'), findsOneWidget);

    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    expect(File('${folder.path}/Physics/Untitled canvas.cnvl').existsSync(), isTrue);

    final title = find.text('Untitled canvas');
    await tester.tap(title, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(title, kind: PointerDeviceKind.mouse);
    await pumpUntilFound(tester, find.byType(TextField));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.enterText(find.byType(TextField), 'Mechanics');
    await tester.tap(find.text('Rename'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Mechanics'));

    await _drawOnScreen(tester);
    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    await pumpUntilFound(tester, find.text('Mechanics'));
    expect(File('${folder.path}/Physics/Mechanics.cnvl').existsSync(), isTrue);
    expect(File('${folder.path}/Physics/Untitled canvas.cnvl').existsSync(), isFalse);

    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    expect(File('${folder.path}/Physics/Untitled canvas.cnvl').existsSync(), isTrue);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    await pumpUntilFound(tester, find.text('Untitled canvas'));

    await tester.tap(find.byTooltip('More actions for Untitled canvas'));
    await pumpUntilFound(tester, find.text('Rename canvas'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Rename canvas'));
    await pumpUntilFound(tester, find.byType(TextField));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.enterText(find.byType(TextField), 'Optics');
    await tester.tap(find.text('Rename'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Optics'));
    expect(File('${folder.path}/Physics/Optics.cnvl').existsSync(), isTrue);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('Notes'));
    final extPath = '${outsideFolder.path}/External.cnvl';
    final extBefore = File(extPath).readAsBytesSync();
    await tester.tap(find.byTooltip('Open file'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    expect(find.text('External'), findsOneWidget);
    await _drawOnScreen(tester);
    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    expect(File(extPath).readAsBytesSync(), isNot(equals(extBefore)));

    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('Settings and per-canvas tool position persist across restarts', (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(() async {
      await _writeStrokeCanvas('${folder.path}/CanvasA.cnvl');
      await _writeStrokeCanvas('${folder.path}/CanvasB.cnvl');
    });

    final store = SettingsStore(directory: settingsDir.path);
    final initial = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => store.save(initial));

    await tester.pumpWidget(buildApp(initial, store));
    await pumpUntilFound(tester, find.text('CanvasA'));

    await tester.tap(find.byTooltip('Settings'));
    await _pumpRealIo(tester);
    await tester.tap(find.byKey(const ValueKey('settings-tab-drawing')));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Bottom'));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Right'));
    await _pumpRealIo(tester);
    await tester.scrollUntilVisible(find.text('One finger'), 200,
        scrollable: find.descendant(of: find.byType(SettingsSheetContent), matching: find.byType(Scrollable)).last);
    await tester.tap(find.text('Palm rejection'));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Draw'));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Move the canvas'));
    await _pumpRealIo(tester);
    await tester.tap(find.byTooltip('Close'));
    await _pumpRealIo(tester);

    await tester.pumpWidget(const SizedBox.shrink());
    final reloaded = await loadSettings(tester, store);
    expect(reloaded.defaultToolPosition, ToolPosition.right);
    expect(reloaded.palmRejection, isFalse);
    expect(reloaded.fingerToPan, isTrue);

    await tester.pumpWidget(buildApp(reloaded, store));
    await pumpUntilFound(tester, find.text('CanvasA'));

    await tester.tap(find.text('CanvasA'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    expect(tester.getCenter(find.byType(CanvasDock)).dx, greaterThan(720));

    await tester.tap(find.byTooltip('More'));
    await _pumpRealIo(tester);
    await tester.tap(find.byKey(const ValueKey('canvas-tool-position')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Bottom').last);
    await _pumpRealIo(tester);
    await tester.tap(find.byTooltip('Close'));
    await _pumpRealIo(tester);
    expect(tester.getCenter(find.byType(CanvasDock)).dy, greaterThan(450));

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('CanvasB'));
    await tester.tap(find.text('CanvasB'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    expect(tester.getCenter(find.byType(CanvasDock)).dx, greaterThan(720));
    expect(tester.getCenter(find.byType(CanvasDock)).dy, 450);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('CanvasA'));
    await tester.tap(find.text('CanvasA').last);
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    expect(tester.getCenter(find.byType(CanvasDock)).dy, greaterThan(450));

    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('the depth gauge follows the zoom, and Home from Bookmarks returns to 1×', (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false)));
    await tester.pump();

    String marker() => tester.widget<DepthGauge>(find.byType(DepthGauge)).readout;
    expect(marker(), '1×');

    await tester.tap(find.byTooltip('Zoom in'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(marker(), '1.5×');
    await tester.tap(find.byKey(const ValueKey('gauge-menu')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Previous view'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(marker(), '1×');

    final center = tester.getCenter(find.byType(CanvasScreen));
    tester.binding.handlePointerEvent(PointerScrollEvent(
      position: center,
      scrollDelta: const Offset(0, 120),
    ));
    await tester.pump(const Duration(milliseconds: 20));
    await tester.pump(const Duration(milliseconds: 20));
    expect(marker(), core.zoomReadout());
    expect(marker(), startsWith('1/'));

    await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
    await tester.pump();
    await tester.tap(find.text('Home'));
    await tester.pump(const Duration(milliseconds: 20));
    expect(core.zoomReadout(), '1×');
    expect(marker(), '1×');
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('dismissing pen setup discards pending changes', (tester) async {
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: const Scaffold()));
    final result = showPenDetectedDialog(context: tester.element(find.byType(Scaffold)), initialPalmRejection: true);
    await tester.pumpAndSettle();
    expect(tester.widget<OneFingerChoice>(find.byType(OneFingerChoice)).selected, isTrue);
    await tester.tap(find.text('Move the canvas'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Draw'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Palm rejection'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  testWidgets('pen popup appears once after first pen stroke lifts, never on finger-only', (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1024, 768);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(() => _writeStrokeCanvas('${folder.path}/Notes.cnvl'));
    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path);
    await tester.runAsync(() => store.save(settings));

    await tester.pumpWidget(buildApp(settings, store));
    await pumpUntilFound(tester, find.text('Notes'));
    await tester.tap(find.text('Notes'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));

    await _drawOnScreen(tester, kind: PointerDeviceKind.touch, pointer: 10);
    await tester.pump();
    expect(find.text('Pen detected'), findsNothing);

    core.loadScene(seed: BigInt.zero, strokes: 0);
    await _drawOnScreen(tester, kind: PointerDeviceKind.stylus, pointer: 11);
    await pumpUntilFound(tester, find.text('Pen detected'));
    final switches = tester.widgetList<Switch>(find.descendant(of: find.byType(Dialog), matching: find.byType(Switch)));
    expect(switches, hasLength(1));
    expect(find.descendant(of: find.byType(Dialog), matching: find.text('Palm rejection')), findsOneWidget);
    expect(find.byType(OneFingerChoice), findsOneWidget);
    expect(switches.map((tile) => tile.activeThumbColor), everyElement(isNull));
    expect(core.canUndo(), isTrue);

    await tester.tap(find.text('Move the canvas'));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Draw'));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Done'));
    await pumpUntilGone(tester, find.text('Pen detected'));
    expect(find.text('Pen detected'), findsNothing);

    final updated = await loadSettings(tester, store);
    expect(updated.penPopupShown, isTrue);
    expect(updated.fingerToPan, isFalse);
    expect(updated.recent.single.path, 'Notes.cnvl');

    await _drawOnScreen(tester, kind: PointerDeviceKind.stylus, pointer: 12);
    await _pumpRealIo(tester);
    expect(find.text('Pen detected'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(buildApp(updated, store));
    await pumpUntilFound(tester, find.text('Notes'));
    await tester.tap(find.text('Notes').first);
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await _drawOnScreen(tester, kind: PointerDeviceKind.stylus, pointer: 13);
    await _pumpRealIo(tester);
    expect(find.text('Pen detected'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('responsive geometry, >= 48px targets, semantics, non-overlap across 4 sizes', (tester) => _onLinux(() async {
    final semantics = tester.ensureSemantics();
    try {

    const viewports = [
      (size: Size(375, 740), minCanvasFraction: 0.70),
      (size: Size(820, 1180), minCanvasFraction: 0.80),
      (size: Size(1180, 820), minCanvasFraction: 0.80),
      (size: Size(1440, 900), minCanvasFraction: 0.80),
    ];

    void checkMinTargets(Finder finder, {double min = 48}) {
      for (final element in finder.evaluate()) {
        final box = element.renderObject as RenderBox;
        expect(box.size.width, greaterThanOrEqualTo(min));
        expect(box.size.height, greaterThanOrEqualTo(min));
      }
    }

    for (final vp in viewports) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = vp.size;

      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: FirstRunScreen(onChooseFolder: () async {}),
      ));
      await tester.pump();
      expect(tester.getSize(find.byType(FilledButton)).height, greaterThanOrEqualTo(48));

      await tester.pumpWidget(MaterialApp(
        home: FolderUnavailableScreen(
          folderPath: '/very/long/path/to/canvas/folder/on/removable/drive',
          onChooseFolder: () async {},
          onRetry: () async {},
        ),
      ));
      await tester.pump();

      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: Scaffold(
          body: SettingsSheetContent(
            initialSettings: DeviceSettings(canvasFolder: folder.path),
            viewportWidth: vp.size.width,
            onSettingsChanged: (s) async => s,
            onPickFolder: () async => null,
            onClose: () {},
          ),
        ),
      ));
      await tester.pump();
      checkMinTargets(find.byType(IconButton));

      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: CanvasesScreen(
          rootPath: folder.path,
          settings: DeviceSettings(canvasFolder: folder.path),
          previewCache: PreviewCache(cacheDirectory: cacheDir.path),
          onOpenCanvas: (_, {origin}) async {},
          onNewCanvas: (_) async {},
          onOpenFile: () async {},
          onSettingsChanged: (s) async => s,
          onPickFolder: () async => null,
          onRootMissing: () {},
        ),
      ));
      await _pumpRealIo(tester);
      checkMinTargets(find.byType(IconButton));

      for (final position in ToolPosition.values) {
        final canvasSettings = DeviceSettings(
          canvasFolder: folder.path,
          defaultToolPosition: position,
          penPopupShown: true,
        );
        await tester.pumpWidget(MaterialApp(
          theme: CanvelisTheme.light(),
          home: CanvasScreen(
            inkLayer: false,
            title: 'My Drawing Canvas',
            settings: canvasSettings,
            onBack: () {},
          ),
        ));
        await tester.pump();

        final topCard = tester.getRect(
          find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(Material)).first,
        );
        final dockRect = tester.getRect(find.byType(CanvasDock));

        expect(topCard.left, greaterThanOrEqualTo(0));
        expect(topCard.top, greaterThanOrEqualTo(0));
        expect(topCard.right, lessThanOrEqualTo(vp.size.width));
        expect(topCard.bottom, lessThanOrEqualTo(vp.size.height));
        expect(dockRect.left, greaterThanOrEqualTo(0));
        expect(dockRect.top, greaterThanOrEqualTo(0));
        expect(dockRect.right, lessThanOrEqualTo(vp.size.width));
        expect(dockRect.bottom, lessThanOrEqualTo(vp.size.height));
        expect(
          topCard.overlaps(dockRect),
          isFalse,
          reason: '${vp.size} ${position.name} topCard $topCard must not overlap dock $dockRect',
        );

        if (vp.size.width >= 1200) {
          expect(topCard.width, lessThanOrEqualTo(720));
          expect(topCard.left, lessThanOrEqualTo(24), reason: 'the title chip sits at the top-left');
          final help = tester.getRect(find.byKey(const ValueKey('header-help')));
          expect(tester.getRect(find.byKey(const ValueKey('inspector-button'))).right, help.left);
          expect(vp.size.width - help.right, lessThanOrEqualTo(32), reason: 'header actions sit at the top-right');
        }

        final viewportArea = vp.size.width * vp.size.height;
        final chromeArea = topCard.width * topCard.height + dockRect.width * dockRect.height;
        final freeFraction = (viewportArea - chromeArea) / viewportArea;
        expect(freeFraction, greaterThanOrEqualTo(vp.minCanvasFraction));

        final dockIcons = find.descendant(of: find.byType(CanvasDock), matching: find.byType(IconButton));
        checkMinTargets(dockIcons, min: 44);
        final dockElements = dockIcons.evaluate().toSet();
        for (final element in find.byType(IconButton).evaluate()) {
          if (!dockElements.contains(element)) {
            final box = element.renderObject as RenderBox;
            expect(box.size.width, greaterThanOrEqualTo(48));
            expect(box.size.height, greaterThanOrEqualTo(48));
          }
          final button = element.widget as IconButton;
          expect(button.tooltip, isNotNull);
          expect(button.tooltip!.isNotEmpty, isTrue);
          expect(tester.getSemantics(find.byWidget(button)).label, isNotEmpty, reason: button.tooltip);
        }
      }

      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    }

    await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      semantics.dispose();
    }
  }));

  testWidgets('leaving canvas after failed save warns user, retries cleanly, or discards on request',
    (tester) => _onLinux(() async {
    final path = '${folder.path}/Notes.cnvl';
    await tester.runAsync(() => _writeStrokeCanvas(path));
    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => store.save(settings));

    for (final size in const [Size(375, 740), Size(820, 1180), Size(1440, 900)]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(buildApp(settings, store));
      await pumpUntilFound(tester, find.text('Notes'));
      await tester.ensureVisible(find.text('Notes'));
      await tester.pump();
      await tester.tap(find.text('Notes'));
      await pumpUntilFound(tester, find.byType(CanvasScreen));

      await tester.runAsync(() => _chmod(path, '444'));
      await _drawOnScreen(tester);
      await tester.tap(find.byTooltip('Back'));
      await pumpUntilFound(tester, find.text('Unsaved ink'));

      expect(tester.takeException(), isNull, reason: 'size=$size');
      expect(find.byType(CanvasScreen), findsOneWidget);
      final retryButton = find.widgetWithText(FilledButton, 'Try again');
      final leaveButton = find.widgetWithText(TextButton, 'Leave without saving');
      expect(retryButton, findsOneWidget);
      expect(leaveButton, findsOneWidget);
      expect(tester.getSize(retryButton).height, greaterThanOrEqualTo(48));
      expect(tester.getSize(leaveButton).height, greaterThanOrEqualTo(48));

      await tester.tapAt(const Offset(5, 5));
      await pumpUntilGone(tester, find.text('Unsaved ink'));
      expect(find.byType(CanvasScreen), findsOneWidget);

      await tester.tap(find.byTooltip('Back'));
      await pumpUntilFound(tester, find.text('Unsaved ink'));

      if (size == const Size(1440, 900)) {
        final bytesBeforeRetry = File(path).readAsBytesSync();
        await tester.runAsync(() => _chmod(path, '600'));
        await tester.tap(retryButton);
        await pumpUntilFound(tester, find.byType(CanvasesScreen));
        expect(find.byType(CanvasScreen), findsNothing);
        expect(File(path).readAsBytesSync(), isNot(equals(bytesBeforeRetry)));
      } else {
        await tester.tap(leaveButton);
        await pumpUntilFound(tester, find.byType(CanvasesScreen));
        expect(find.byType(CanvasScreen), findsNothing);
        await tester.runAsync(() => _chmod(path, '600'));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }));

  testWidgets('rapid settings saves in pen dialog and settings sheet keep the newest choices',
    (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(() => _writeStrokeCanvas('${folder.path}/Notes.cnvl'));
    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path);
    await tester.runAsync(() => store.save(settings));

    await tester.pumpWidget(buildApp(settings, store));
    await pumpUntilFound(tester, find.text('Notes'));
    await tester.tap(find.text('Notes'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));

    await _drawOnScreen(tester, kind: PointerDeviceKind.stylus, pointer: 21);
    await tester.pump();
    expect(find.text('Pen detected'), findsOneWidget);
    await tester.tap(find.text('Palm rejection'));
    await _pumpRealIo(tester, 8);
    await tester.tap(find.text('Done'));
    await pumpUntilGone(tester, find.text('Pen detected'));

    var saved = await loadSettings(tester, store);
    expect(saved.penPopupShown, isTrue);
    expect(saved.palmRejection, isFalse);
    expect(saved.fingerToPan, isTrue);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    await tester.tap(find.byTooltip('Settings'));
    await pumpUntilFound(tester, find.byType(SettingsSheetContent));
    await tester.tap(find.byKey(const ValueKey('settings-tab-drawing')));
    await tester.pump();

    await tester.scrollUntilVisible(find.text('One finger'), 200,
        scrollable: find.descendant(of: find.byType(SettingsSheetContent), matching: find.byType(Scrollable)).last);
    await tester.tap(find.text('Palm rejection'));
    await tester.pump();
    await tester.tap(find.text('Move the canvas'));
    await _pumpRealIo(tester, 8);
    await tester.tap(find.text('Draw'));
    await _pumpRealIo(tester, 8);

    expect(find.textContaining('SettingsSaveException'), findsNothing);
    final switches = tester.widgetList<Switch>(find.byType(Switch)).toList();
    expect(switches[0].value, isTrue);
    expect(tester.widget<OneFingerChoice>(find.byType(OneFingerChoice)).selected, isFalse);

    saved = await loadSettings(tester, store);
    expect(saved.palmRejection, isTrue);
    expect(saved.fingerToPan, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('symlinked canvas root preserves subfolder breadcrumbs, back button, and folder on canvas back',
    (tester) => _onLinux(() async {
    final realRoot = Directory('${root.path}/real-notes')..createSync();
    final mathDir = Directory('${realRoot.path}/Math')..createSync();
    await tester.runAsync(() => _writeStrokeCanvas('${mathDir.path}/Calculus.cnvl'));
    final linkRoot = Link('${root.path}/notes-link')..createSync(realRoot.path);

    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: linkRoot.path, penPopupShown: true);
    await tester.runAsync(() => store.save(settings));

    for (final size in const [Size(375, 740), Size(820, 1180), Size(1440, 900)]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(buildApp(settings, store));
      await pumpUntilFound(tester, find.text('Math'));

      await tester.tap(find.text('Math'));
      await pumpUntilFound(tester, find.text('Calculus'));
      expect(tester.takeException(), isNull, reason: 'size=$size');
      expect(find.byTooltip('Back'), findsOneWidget, reason: 'size=$size');
      expect(find.text('Math'), findsWidgets);

      await tester.tap(find.text('Calculus'));
      await pumpUntilFound(tester, find.byType(CanvasScreen));
      await tester.tap(find.byTooltip('Back'));
      await pumpUntilFound(tester, find.byType(CanvasesScreen));
      await pumpUntilFound(tester, find.text('Calculus'));
      expect(find.byTooltip('Back'), findsOneWidget, reason: 'size=$size');
      expect(find.text('Math'), findsWidgets, reason: 'size=$size');

      await tester.tap(find.byTooltip('Back'));
      await tester.pump();
      await pumpUntilFound(tester, find.text('Math'));
      expect(find.byTooltip('Back'), findsNothing, reason: 'size=$size');
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }));

  testWidgets('folder readability is cached across rebuilds and refreshes on retry or chmod 000',
    (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => store.save(settings));

    var checks = 0;
    var readable = true;
    await tester.pumpWidget(buildApp(
      settings,
      store,
      isFolderReadable: (path) {
        checks++;
        return readable && Directory(path).existsSync();
      },
    ));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    expect(checks, 1);

    await tester.tap(find.byTooltip('Settings'));
    await _pumpRealIo(tester);
    await tester.tap(find.byKey(const ValueKey('settings-tab-drawing')));
    await _pumpRealIo(tester);
    await tester.ensureVisible(find.text('One finger'));
    await tester.pump();
    await tester.tap(find.text('Palm rejection'));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Draw'));
    await _pumpRealIo(tester);
    await tester.tap(find.text('Move the canvas'));
    await _pumpRealIo(tester);
    await tester.tap(find.byTooltip('Close'));
    await _pumpRealIo(tester);
    expect((await loadSettings(tester, store)).fingerToPan, isTrue);
    expect(checks, 1, reason: 'rebuilds from settings toggles must not re-list the canvas root');

    await tester.pumpWidget(const SizedBox.shrink());
    checks = 0;
    readable = false;
    await tester.pumpWidget(buildApp(
      settings,
      store,
      isFolderReadable: (path) {
        checks++;
        return readable;
      },
    ));
    await tester.pump();
    expect(find.byType(FolderUnavailableScreen), findsOneWidget);
    expect(checks, 1);

    readable = true;
    await tester.tap(find.text('Try again'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    expect(checks, 2);

    await tester.runAsync(() => _chmod(folder.path, '000'));
    await tester.pumpWidget(const SizedBox.shrink());
    var rootMissingCalls = 0;
    await tester.pumpWidget(MaterialApp(
      home: CanvasesScreen(
        rootPath: folder.path,
        settings: settings,
        previewCache: PreviewCache(cacheDirectory: cacheDir.path),
        refreshToken: 0,
        onOpenCanvas: (_, {origin}) async {},
        onNewCanvas: (_) async {},
        onOpenFile: () async {},
        onSettingsChanged: (s) async => s,
        onPickFolder: () async => null,
        onRootMissing: () => rootMissingCalls++,
      ),
    ));
    await pumpUntil(tester, () => rootMissingCalls > 0);
    expect(rootMissingCalls, 1);
    await tester.runAsync(() => _chmod(folder.path, '700'));
    await tester.pumpWidget(const SizedBox.shrink());
  }));
}
