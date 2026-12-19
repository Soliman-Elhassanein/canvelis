import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/folder_picker.dart';
import 'package:canvelis/screens/trash.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/theme/zoom_route.dart';

Future<void> _onLinux(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump(ZoomSwitcher.duration + const Duration(milliseconds: 20));
}

Future<void> _settleAnimations(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _tapMenu(WidgetTester tester, String tooltip, String item) async {
  await _settleAnimations(tester);
  await tester.tap(find.byTooltip(tooltip));
  await _pumpUntilFound(tester, find.text(item));
  await _settleAnimations(tester);
  await tester.tap(find.text(item));
  await _settleAnimations(tester);
}

Future<void> _pumpUntilGone(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 60 && finder.evaluate().isNotEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _pumpRealIo(WidgetTester tester, [int steps = 5]) async {
  for (var i = 0; i < steps; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _writeStrokeCanvas(String path) async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1000, height: 1200, frameIntervalUs: BigInt.from(16_667));
  core.pointerDown(id: BigInt.one, x: 180, y: 240, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: 520, y: 440, tUs: BigInt.from(1000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
  final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
  await File(path).writeAsBytes(bytes, flush: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory folder;
  late Directory settingsDir;
  late Directory cacheDir;
  late Directory journalDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-ft-ui-');
    folder = Directory('${root.path}/canvases')..createSync();
    settingsDir = Directory('${root.path}/settings')..createSync();
    cacheDir = Directory('${root.path}/cache')..createSync();
    journalDir = Directory('${root.path}/journal')..createSync();
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  tearDown(() async {
    if (root.existsSync()) await root.delete(recursive: true);
  });

  CanvelisApp buildApp(SettingsStore store, DeviceSettings settings, {TrashStore? trashStore}) =>
      CanvelisApp(
        initialSettings: settings,
        settingsStore: store,
        previewCache: PreviewCache(cacheDirectory: cacheDir.path),
        journalDirectory: journalDir.path,
        trashStore: trashStore,
        inkLayer: false,
      );

  testWidgets('folder rename, move picker self-block, copy collision, and corrupt row actions work in UI',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(() async {
      final physics = Directory('${folder.path}/Physics')..createSync();
      Directory('${physics.path}/Labs').createSync();
      Directory('${folder.path}/Archive').createSync();
      await _writeStrokeCanvas('${physics.path}/Waves.cnvl');
      await _writeStrokeCanvas('${folder.path}/Archive/Waves.cnvl');
      File('${folder.path}/Broken.cnvl').writeAsBytesSync(utf8.encode('bad'), flush: true);
    });

    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => store.save(settings));

    await tester.pumpWidget(buildApp(store, settings));
    await _pumpUntilFound(tester, find.text('Physics'));

    // Open Corrupt row menu: Rename/Move/Copy/Delete are present (no Open).
    await _settleAnimations(tester);
    await tester.tap(find.byTooltip('More actions for Broken'));
    await _pumpUntilFound(tester, find.text('Rename canvas'));
    await _settleAnimations(tester);
    expect(find.text('Rename canvas'), findsOneWidget);
    expect(find.text('Move'), findsOneWidget);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);
    expect(find.text('Open'), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await _pumpUntilGone(tester, find.text('Move'));
    await _settleAnimations(tester);

    // Rename folder Physics -> Science.
    await _tapMenu(tester, 'More actions for Physics', 'Rename folder');
    await _pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Science');
    await tester.tap(find.text('Rename'));
    await _pumpUntilGone(tester, find.byType(AlertDialog));
    await _pumpUntilFound(tester, find.text('Science'));
    expect(Directory('${folder.path}/Science').existsSync(), isTrue);

    // Move folder picker disables moving Science into itself and its child, allows Archive.
    await _tapMenu(tester, 'More actions for Science', 'Move');
    await _pumpUntilFound(tester, find.byType(FolderPickerDialog));
    await _pumpUntilFound(tester, find.text("Can't move into itself"));
    expect(find.text("Can't move into itself"), findsOneWidget);
    final moveBtnDisabled = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Move here'),
    );
    expect(moveBtnDisabled.onPressed, isNull);

    await tester.tap(find.descendant(
      of: find.byType(FolderPickerDialog),
      matching: find.text('Archive'),
    ));
    await _pumpRealIo(tester);
    final moveBtnEnabled = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Move here'),
    );
    expect(moveBtnEnabled.onPressed, isNotNull);
    await tester.tap(find.widgetWithText(FilledButton, 'Move here'));
    await _pumpUntilGone(tester, find.byType(FolderPickerDialog));
    await _pumpUntilGone(tester, find.text('Science'));
    await _pumpUntilFound(tester, find.text('Archive'));
    await _settleAnimations(tester);
    expect(Directory('${folder.path}/Archive/Science').existsSync(), isTrue);

    // Enter Archive -> Science and copy Waves into Archive (collides -> Waves 2).
    await tester.tap(find.text('Archive'));
    await _pumpUntilFound(tester, find.text('Science'));
    await tester.tap(find.text('Science'));
    await _pumpUntilFound(tester, find.text('Labs'));
    await _pumpUntilFound(tester, find.byTooltip('More actions for Waves'));

    await _tapMenu(tester, 'More actions for Waves', 'Copy');
    await _pumpUntilFound(tester, find.byType(FolderPickerDialog));
    await tester.tap(find.descendant(
      of: find.byType(FolderPickerDialog),
      matching: find.text('Archive'),
    ));
    await _pumpRealIo(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Copy here'));
    await _pumpUntilGone(tester, find.byType(FolderPickerDialog));
    await _pumpUntilFound(tester, find.text('Copied as "Waves 2".'));
    expect(File('${folder.path}/Archive/Waves 2.cnvl').existsSync(), isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('delete shows Undo banner, Trash lists countdowns, restores, and confirms permanent delete',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(() async {
      final notesDir = Directory('${folder.path}/Physics')..createSync();
      await _writeStrokeCanvas('${notesDir.path}/Waves.cnvl');
      await _writeStrokeCanvas('${folder.path}/Draft.cnvl');
    });

    final now = DateTime.utc(2026, 12, 6, 12, 0, 0);
    final trashStore = TrashStore(now: () => now);
    final store = SettingsStore(directory: settingsDir.path);
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => store.save(settings));

    await tester.pumpWidget(buildApp(store, settings, trashStore: trashStore));
    await _pumpUntilFound(tester, find.text('Draft'));

    // Delete Draft -> Undo restores immediately.
    await _tapMenu(tester, 'More actions for Draft', 'Delete');
    await _pumpUntilFound(tester, find.text('Moved "Draft" to Trash'));
    expect(find.text('Draft'), findsNothing);
    await _settleAnimations(tester);
    await tester.tap(find.text('Undo'));
    await _pumpUntilFound(tester, find.text('Draft'));
    expect(File('${folder.path}/Draft.cnvl').existsSync(), isTrue);

    // Delete Draft & Physics -> open Trash, inspect rows, test permanent confirmation + restore.
    await _tapMenu(tester, 'More actions for Draft', 'Delete');
    await _pumpUntilGone(tester, find.text('Draft'));
    await _pumpUntilFound(tester, find.byTooltip('More actions for Physics'));

    await _tapMenu(tester, 'More actions for Physics', 'Delete');
    await _pumpUntilGone(tester, find.text('Physics'));

    await tester.tap(find.byTooltip('Trash'));
    await _pumpUntilFound(tester, find.byType(TrashScreen));
    await _pumpUntilFound(tester, find.text('Draft'));
    expect(find.text('Physics'), findsOneWidget);
    expect(find.text('Canvas · From Canvases'), findsOneWidget);
    expect(find.text('Folder · From Canvases'), findsOneWidget);
    expect(find.text('30 days left'), findsNWidgets(2));

    // Tapping a trashed item shows dialog and never opens the canvas editor.
    await tester.tap(find.text('Draft'));
    await _pumpUntilFound(tester, find.textContaining('cannot be opened for drawing'));
    expect(find.byType(CanvasScreen), findsNothing);
    await tester.tap(find.text('Cancel'));
    await _pumpUntilGone(tester, find.textContaining('cannot be opened for drawing'));

    // Permanent delete asks confirmation first; Cancel preserves, confirm removes.
    await tester.tap(find.byTooltip('Delete Draft permanently'));
    await _pumpUntilFound(tester, find.text('Delete permanently?'));
    await tester.tap(find.text('Cancel'));
    await _pumpUntilGone(tester, find.text('Delete permanently?'));
    expect(find.text('Draft'), findsOneWidget);

    await tester.tap(find.byTooltip('Delete Draft permanently'));
    await _pumpUntilFound(tester, find.text('Delete permanently?'));
    await tester.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
    await _pumpUntilGone(tester, find.text('Draft'));

    // Restore Physics -> appears back on Canvases screen after Back.
    await _pumpUntilFound(tester, find.byTooltip('Restore Physics'));
    await _settleAnimations(tester);
    await tester.tap(find.byTooltip('Restore Physics'));
    await _pumpUntilGone(tester, find.text('Physics'));
    expect(find.text('Trash is empty'), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await _pumpUntilFound(tester, find.byType(CanvasesScreen));
    await _pumpUntilFound(tester, find.text('Physics'));
    expect(File('${folder.path}/Physics/Waves.cnvl').existsSync(), isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('subfolder search defaults to current folder, Search all toggles scope, Esc restores view',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(() async {
      final y1 = Directory('${folder.path}/Year 1')..createSync();
      final physics = Directory('${y1.path}/Physics')..createSync();
      final chem = Directory('${folder.path}/Chemistry')..createSync();
      await _writeStrokeCanvas('${physics.path}/Waves Lab.cnvl');
      await _writeStrokeCanvas('${chem.path}/Organic Lab.cnvl');
      await _writeStrokeCanvas('${folder.path}/Trashed Lab.cnvl');
    });

    final store = SettingsStore(directory: settingsDir.path);
    final trashStore = TrashStore();
    await tester.runAsync(() => trashStore.moveToTrash(folder.path, '${folder.path}/Trashed Lab.cnvl'));
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    await tester.runAsync(() => store.save(settings));

    await tester.pumpWidget(buildApp(store, settings, trashStore: trashStore));
    await _pumpUntilFound(tester, find.text('Year 1'));

    await tester.tap(find.text('Year 1'));
    await _pumpUntilFound(tester, find.text('Physics'));
    await tester.tap(find.text('Physics'));
    await _pumpUntilFound(tester, find.text('Waves Lab'));

    // Trigger Search with Ctrl+F.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _pumpUntilFound(tester, find.text('Searching in Physics'));

    await tester.enterText(find.byType(TextField), 'lab');
    await _pumpRealIo(tester);
    expect(find.text('Waves Lab'), findsOneWidget);
    expect(find.text('Organic Lab'), findsNothing);
    expect(find.text('Trashed Lab'), findsNothing);

    // Enable Search all -> shows Organic Lab too (still excluding Trash).
    await tester.tap(find.byType(Switch));
    await _pumpUntilFound(tester, find.text('Organic Lab'));
    expect(find.text('Waves Lab'), findsOneWidget);
    expect(find.text('Trashed Lab'), findsNothing);
    expect(find.text('Search all'), findsOneWidget);

    // Close search with Esc -> returns directly to Physics folder view.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _pumpUntilGone(tester, find.text('Search all'));
    await _pumpRealIo(tester);
    expect(find.text('Search all'), findsNothing);
    expect(find.text('Waves Lab'), findsOneWidget);
    expect(find.text('Organic Lab'), findsNothing);
    expect(find.text('Physics'), findsWidgets);

    // Search -> tap matching folder navigates into it cleanly.
    await tester.tap(find.byTooltip('Search'));
    await _pumpUntilFound(tester, find.text('Search all'));
    await tester.tap(find.byType(Switch));
    await tester.enterText(find.byType(TextField), 'chem');
    await _pumpUntilFound(tester, find.text('Chemistry'));
    await tester.tap(find.text('Chemistry'));
    await _pumpUntilFound(tester, find.text('Organic Lab'));
    expect(find.text('Search all'), findsNothing);
    expect(find.text('Chemistry'), findsWidgets);

    await tester.pumpWidget(const SizedBox.shrink());
  }));

  testWidgets('all new screens and dialogs have >= 48px targets, tooltips, semantics, and 0 overflow across 4 sizes',
      (tester) => _onLinux(() async {
    final semantics = tester.ensureSemantics();
    try {
      await tester.runAsync(() async {
        final physics = Directory('${folder.path}/Physics')..createSync();
        await _writeStrokeCanvas('${physics.path}/Waves.cnvl');
        await _writeStrokeCanvas('${folder.path}/Draft.cnvl');
        await _writeStrokeCanvas('${folder.path}/Old.cnvl');
      });

      final trashStore = TrashStore();
      await tester.runAsync(() => trashStore.moveToTrash(folder.path, '${folder.path}/Old.cnvl'));
      final store = SettingsStore(directory: settingsDir.path);
      final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
      await tester.runAsync(() => store.save(settings));

      void verifyButtonsAndSemantics(Size size, String screenName) {
        expect(tester.takeException(), isNull, reason: '$screenName at $size threw exception');
        for (final finder in [
          find.byType(IconButton),
          find.byType(TextButton),
          find.byType(OutlinedButton),
          find.byType(FilledButton),
        ]) {
          for (final element in finder.evaluate()) {
            final box = element.renderObject as RenderBox;
            expect(box.size.width, greaterThanOrEqualTo(48),
                reason: '$screenName $size width ${box.size}');
            expect(box.size.height, greaterThanOrEqualTo(48),
                reason: '$screenName $size height ${box.size}');
          }
        }
        for (final element in find.byType(IconButton).evaluate()) {
          final btn = element.widget as IconButton;
          expect(btn.tooltip, isNotNull, reason: '$screenName $size missing IconButton tooltip');
          expect(btn.tooltip!.isNotEmpty, isTrue);
        }
      }

      for (final size in const [
        Size(375, 740),
        Size(820, 1180),
        Size(1180, 820),
        Size(1440, 900),
      ]) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;

        // 1. Canvases screen with populated folder & Trash badge.
        await tester.pumpWidget(buildApp(store, settings, trashStore: trashStore));
        await _pumpUntilFound(tester, find.text('Physics'));
        await _pumpRealIo(tester);
        verifyButtonsAndSemantics(size, 'Canvases');

        // 2. Folder picker dialog.
        await _tapMenu(tester, 'More actions for Physics', 'Move');
        await _pumpUntilFound(tester, find.byType(FolderPickerDialog));
        verifyButtonsAndSemantics(size, 'FolderPickerDialog');
        await tester.tap(find.text('Cancel'));
        await _pumpUntilGone(tester, find.byType(FolderPickerDialog));

        // 3. Search view inside subfolder.
        await tester.tap(find.text('Physics'));
        await _pumpUntilFound(tester, find.text('Waves'));
        await tester.tap(find.byTooltip('Search'));
        await _pumpUntilFound(tester, find.text('Search all'));
        await tester.enterText(find.byType(TextField), 'waves');
        await _pumpRealIo(tester);
        verifyButtonsAndSemantics(size, 'SearchView');
        await tester.tap(find.byTooltip('Close search'));
        await _pumpUntilGone(tester, find.text('Search all'));

        // 4. Trash screen + permanent delete confirmation + Empty Trash confirmation dialog.
        await tester.tap(find.byTooltip('Trash'));
        await _pumpUntilFound(tester, find.byType(TrashScreen));
        await _pumpUntilFound(tester, find.text('Old'));
        await _settleAnimations(tester);
        verifyButtonsAndSemantics(size, 'TrashScreen');

        await tester.tap(find.byTooltip('Delete Old permanently'));
        await _pumpUntilFound(tester, find.text('Delete permanently?'));
        await _settleAnimations(tester);
        verifyButtonsAndSemantics(size, 'TrashConfirmDialog');
        await tester.tap(find.text('Cancel'));
        await _pumpUntilGone(tester, find.text('Delete permanently?'));

        await tester.tap(find.byTooltip('Empty Trash'));
        await _pumpUntilFound(tester, find.text('Empty Trash?'));
        await _settleAnimations(tester);
        verifyButtonsAndSemantics(size, 'EmptyTrashConfirmDialog');
        await tester.tap(find.text('Cancel'));
        await _pumpUntilGone(tester, find.text('Empty Trash?'));

        await tester.tap(find.byTooltip('Back'));
        await _pumpUntilFound(tester, find.byType(CanvasesScreen));

        // 5. Undo snackbar on 375px phone alongside FAB.
        if (size.width == 375) {
          await _settleAnimations(tester);
          await tester.tap(find.byTooltip('Back'));
          await _pumpUntilFound(tester, find.text('Draft'));
          await _tapMenu(tester, 'More actions for Draft', 'Delete');
          await _pumpUntilFound(tester, find.text('Undo'));
          await _settleAnimations(tester);
          expect(tester.takeException(), isNull, reason: 'Undo snackbar at $size');
          await tester.tap(find.text('Undo'));
          await _pumpUntilFound(tester, find.text('Draft'));
        }

        await tester.pumpWidget(const SizedBox.shrink());
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    } finally {
      semantics.dispose();
    }
  }));
}
