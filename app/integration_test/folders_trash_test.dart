import 'dart:io';

import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/folder_picker.dart';
import 'package:canvelis/screens/trash.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 120 && finder.evaluate().isEmpty; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump(const Duration(milliseconds: 25));
  }
}

Future<void> _pumpUntilGone(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 120 && finder.evaluate().isNotEmpty; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump(const Duration(milliseconds: 25));
  }
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _tapMenu(WidgetTester tester, String tooltip, String item) async {
  await _settle(tester);
  await tester.tap(find.byTooltip(tooltip));
  await _pumpUntilFound(tester, find.text(item));
  await _settle(tester);
  await tester.tap(find.text(item));
  await _settle(tester);
}

Future<void> _drawStroke(WidgetTester tester, Offset from, Offset to) async {
  final gesture = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.moveTo(to);
  await tester.pump(const Duration(milliseconds: 16));
  await gesture.up();
  await tester.pump(const Duration(milliseconds: 16));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  late Directory root;
  late Directory canvasRoot;
  late Directory outsideDir;
  late Directory settingsDir;
  late Directory cacheDir;
  late Directory journalDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-ft-int-');
    canvasRoot = Directory('${root.path}/Canvases')..createSync();
    outsideDir = Directory('${root.path}/Outside')..createSync();
    settingsDir = Directory('${root.path}/settings')..createSync();
    cacheDir = Directory('${root.path}/cache')..createSync();
    journalDir = Directory('${root.path}/journal')..createSync();
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  testWidgets('folder organization, copy independence, Trash restore, and Search work in Linux app',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final store = SettingsStore(directory: settingsDir.path);
    final trashStore = TrashStore();
    final settings = DeviceSettings(canvasFolder: canvasRoot.path, penPopupShown: true);
    await store.save(settings);

    File('${outsideDir.path}/External.cnvl').writeAsBytesSync(const [1, 2, 3, 4], flush: true);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: cacheDir.path),
      journalDirectory: journalDir.path,
      trashStore: trashStore,
      inkLayer: false,
    ));
    await _pumpUntilFound(tester, find.byType(CanvasesScreen));

    // Create Physics and Archive, enter Physics, create and rename Waves, copy -> Waves 2.
    await tester.tap(find.byTooltip('New folder'));
    await _pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Physics');
    await tester.tap(find.text('Create'));
    await _pumpUntilGone(tester, find.byType(AlertDialog));
    await _pumpUntilFound(tester, find.text('Physics'));

    await tester.tap(find.byTooltip('New folder'));
    await _pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Archive');
    await tester.tap(find.text('Create'));
    await _pumpUntilGone(tester, find.byType(AlertDialog));
    await _pumpUntilFound(tester, find.text('Archive'));

    await tester.tap(find.text('Physics'));
    await _pumpUntilFound(tester, find.text('No canvases here yet'));
    await tester.tap(find.text('New canvas'));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _drawStroke(tester, const Offset(300, 300), const Offset(500, 360));
    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.byType(CanvasesScreen));
    await _pumpUntilFound(tester, find.text('Untitled canvas'));

    await _tapMenu(tester, 'More actions for Untitled canvas', 'Rename canvas');
    await _pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Waves');
    await tester.tap(find.text('Rename'));
    await _pumpUntilGone(tester, find.byType(AlertDialog));
    await _pumpUntilFound(tester, find.text('Waves'));

    await _tapMenu(tester, 'More actions for Waves', 'Copy');
    await _pumpUntilFound(tester, find.byType(FolderPickerDialog));
    await tester.tap(find.widgetWithText(FilledButton, 'Copy here'));
    await _pumpUntilGone(tester, find.byType(FolderPickerDialog));
    await _pumpUntilFound(tester, find.text('Waves 2'));

    final wavesFile = File('${canvasRoot.path}/Physics/Waves.cnvl');
    final wavesCopyFile = File('${canvasRoot.path}/Physics/Waves 2.cnvl');
    final wavesOriginalBytes = wavesFile.readAsBytesSync();
    final idOrig = await core.openDocument(bytes: wavesOriginalBytes);
    final idCopy = await core.openDocument(bytes: wavesCopyFile.readAsBytesSync());
    expect(idCopy, isNot(equals(idOrig)));

    // Edit Waves 2 in the app -> Waves stays untouched.
    await tester.tap(find.text('Waves 2'));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _drawStroke(tester, const Offset(350, 420), const Offset(520, 460));
    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.byType(CanvasesScreen));
    expect(wavesFile.readAsBytesSync(), wavesOriginalBytes);

    // Go back to root, rename Physics -> Science, move Science into Archive.
    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.text('Physics'));
    await _tapMenu(tester, 'More actions for Physics', 'Rename folder');
    await _pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Science');
    await tester.tap(find.text('Rename'));
    await _pumpUntilGone(tester, find.byType(AlertDialog));
    await _pumpUntilFound(tester, find.text('Science'));

    await _tapMenu(tester, 'More actions for Science', 'Move');
    await _pumpUntilFound(tester, find.byType(FolderPickerDialog));
    expect(find.text("Can't move into itself"), findsWidgets);
    await tester.tap(find.descendant(
      of: find.byType(FolderPickerDialog),
      matching: find.text('Archive'),
    ));
    await _settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Move here'));
    await _pumpUntilGone(tester, find.byType(FolderPickerDialog));
    await _pumpUntilGone(tester, find.text('Science'));
    expect(File('${canvasRoot.path}/Archive/Science/Waves.cnvl').readAsBytesSync(), wavesOriginalBytes);

    // Delete & Undo vs Trash + missing-parent restore.
    await tester.tap(find.byTooltip('New folder'));
    await _pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Temp');
    await tester.tap(find.text('Create'));
    await _pumpUntilGone(tester, find.byType(AlertDialog));
    await _pumpUntilFound(tester, find.text('Temp'));

    await tester.tap(find.text('Temp'));
    await _pumpUntilFound(tester, find.text('No canvases here yet'));
    await tester.tap(find.text('New canvas'));
    await _pumpUntilFound(tester, find.byType(CanvasScreen));
    await _drawStroke(tester, const Offset(250, 250), const Offset(350, 290));
    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.text('Untitled canvas'));

    // Quick Undo banner restore.
    await _tapMenu(tester, 'More actions for Untitled canvas', 'Delete');
    await _pumpUntilFound(tester, find.text('Undo'));
    await _settle(tester);
    await tester.tap(find.text('Undo'));
    await _pumpUntilFound(tester, find.text('Untitled canvas'));

    // Delete Temp's canvas, then permanently delete Temp folder, then restore canvas -> recreates Temp.
    await _tapMenu(tester, 'More actions for Untitled canvas', 'Delete');
    await _pumpUntilGone(tester, find.text('Untitled canvas'));
    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.text('Temp'));
    await _tapMenu(tester, 'More actions for Temp', 'Delete');
    await _pumpUntilGone(tester, find.text('Temp'));

    await tester.tap(find.byTooltip('Trash'));
    await _pumpUntilFound(tester, find.byType(TrashScreen));
    await _pumpUntilFound(tester, find.text('Temp'));
    await _pumpUntilFound(tester, find.text('Untitled canvas'));

    await tester.tap(find.byTooltip('Delete Temp permanently'));
    await _pumpUntilFound(tester, find.text('Delete permanently?'));
    await tester.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
    await _pumpUntilGone(tester, find.text('Temp'));

    await tester.tap(find.byTooltip('Restore Untitled canvas'));
    await _pumpUntilGone(tester, find.text('Untitled canvas'));
    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.text('Temp'));
    expect(File('${canvasRoot.path}/Temp/Untitled canvas.cnvl').existsSync(), isTrue);

    // Subfolder search + Search all switch + Trash exclusion.
    await _tapMenu(tester, 'More actions for Archive', 'Open');
    await _pumpUntilFound(tester, find.text('Science'));
    await tester.tap(find.text('Science'));
    await _pumpUntilFound(tester, find.text('Waves'));

    await tester.tap(find.byTooltip('Search'));
    await _pumpUntilFound(tester, find.text('Search all'));
    await tester.enterText(find.byType(TextField), 'untitled');
    await _settle(tester);
    expect(find.text('No matches in Science'), findsOneWidget);

    await tester.tap(find.text('Search all folders'));
    await _pumpUntilFound(tester, find.text('Untitled canvas'));
    await tester.tap(find.byTooltip('Close search'));
    await _pumpUntilGone(tester, find.text('Search all'));
    expect(find.text('Waves'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(File('${outsideDir.path}/External.cnvl').readAsBytesSync(), const [1, 2, 3, 4]);

    // Check 4 screen sizes in the running Linux app for zero overflow or layout exceptions.
    for (final size in const [
      Size(375, 740),
      Size(820, 1180),
      Size(1180, 820),
      Size(1440, 900),
    ]) {
      tester.view.physicalSize = size;
      await _settle(tester);
      expect(tester.takeException(), isNull, reason: 'Canvases at $size');

      await tester.tap(find.byTooltip('Search'));
      await _pumpUntilFound(tester, find.text('Search all'));
      await _settle(tester);
      expect(tester.takeException(), isNull, reason: 'Search at $size');
      await tester.tap(find.byTooltip('Close search'));
      await _pumpUntilGone(tester, find.text('Search all'));

      await tester.tap(find.byTooltip('Trash'));
      await _pumpUntilFound(tester, find.byType(TrashScreen));
      await _settle(tester);
      expect(tester.takeException(), isNull, reason: 'Trash at $size');
      await tester.tap(find.byTooltip('Back'));
      await _pumpUntilFound(tester, find.byType(CanvasesScreen));
    }

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
