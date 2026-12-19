import 'dart:async' show unawaited;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/zoom_route.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pump(ZoomSwitcher.duration + const Duration(milliseconds: 20));
}

Future<void> _withPlatform(TargetPlatform platform, Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = platform;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  Future<(Directory root, Directory folder, String canvasPath, Uint8List initialBytes)>
      createWorkspace(WidgetTester tester) async {
    final root = (await tester.runAsync(() => Directory.systemTemp.createTemp('canvelis-close-')))!;
    addTearDown(() => root.delete(recursive: true));
    final folder = Directory('${root.path}/Canvases')..createSync();
    final canvasPath = '${folder.path}/Notes.cnvl';
    late Uint8List initialBytes;
    await tester.runAsync(() async {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      initialBytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
      await File(canvasPath).writeAsBytes(initialBytes, flush: true);
    });
    return (root, folder, canvasPath, initialBytes);
  }

  Future<void> pumpDeskApp(
    WidgetTester tester, {
    required Directory root,
    required Directory folder,
    Size size = const Size(1280, 800),
    ThemeChoice themeChoice = ThemeChoice.light,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);

    final settings = DeviceSettings(
      canvasFolder: folder.path,
      themeChoice: themeChoice,
      penPopupShown: true,
      seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
    );
    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: SettingsStore(directory: '${root.path}/settings'),
      previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
      journalDirectory: '${root.path}/journal',
      trashStore: TrashStore(),
      inkLayer: false,
    ));
    await _pumpUntilFound(tester, find.text('Notes'));
  }

  for (final platform in [TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.macOS]) {
    testWidgets('desktop close dialog on the Desk cancels on Cancel/Escape and exits on Close (${platform.name})',
        (tester) async {
      await _withPlatform(platform, () async {
        final (root, folder, _, _) = await createWorkspace(tester);
        await pumpDeskApp(tester, root: root, folder: folder);

        final cancelExit = tester.binding.handleRequestAppExit();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsOneWidget);
        expect(find.text('Close Canvelis?'), findsOneWidget);
        expect(find.text('Are you sure you want to close Canvelis?'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('exit-cancel-button')));
        await tester.pumpAndSettle();
        expect(await cancelExit, ui.AppExitResponse.cancel);
        expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsNothing);
        expect(find.text('Notes'), findsOneWidget);

        // Escape dismisses and cancels exit too.
        final escapeExit = tester.binding.handleRequestAppExit();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(await escapeExit, ui.AppExitResponse.cancel);

        // Duplicate request while dialog is open stays at one dialog and returns cancel.
        final confirmExit = tester.binding.handleRequestAppExit();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        final duplicateExit = tester.binding.handleRequestAppExit();
        expect(await duplicateExit, ui.AppExitResponse.cancel);
        expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('exit-confirm-button')));
        await tester.pumpAndSettle();
        expect(await confirmExit, ui.AppExitResponse.exit);

        await tester.pumpWidget(const SizedBox.shrink());
      });
    });
  }

  testWidgets('on a canvas Cancel keeps ink unsaved and open, while Close saves before exiting', (tester) async {
    await _withPlatform(TargetPlatform.linux, () async {
      final (root, folder, canvasPath, initialBytes) = await createWorkspace(tester);
      await pumpDeskApp(tester, root: root, folder: folder);

      await tester.tap(find.text('Notes').first);
      await _pumpUntilFound(tester, find.byType(CanvasScreen));

      // Queue a stroke before exit confirmation.
      final gesture = await tester.startGesture(const Offset(300, 320), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveTo(const Offset(420, 380));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();

      final cancelExit = tester.binding.handleRequestAppExit();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsOneWidget);
      expect(find.text('Your canvas will be saved before closing.'), findsOneWidget);
      expect(File(canvasPath).readAsBytesSync(), equals(initialBytes));

      await tester.tap(find.byKey(const ValueKey('exit-cancel-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(await cancelExit, ui.AppExitResponse.cancel);
      expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsNothing);
      expect(find.byType(CanvasScreen), findsOneWidget);

      final confirmExit = tester.binding.handleRequestAppExit();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byKey(const ValueKey('exit-confirm-button')));
      ui.AppExitResponse? confirmed;
      unawaited(confirmExit.then((value) => confirmed = value));
      for (var i = 0; i < 100 && confirmed == null; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(confirmed, ui.AppExitResponse.exit);
      await tester.runAsync(() async {
        final savedBytes = await File(canvasPath).readAsBytes();
        expect(await core.openDocument(bytes: savedBytes), isNotNull);
        core.invalidateTiles();
        final frame = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.from(16_667));
        expect(frame.tiles.any((t) => (t.changedMesh?.vertices.length ?? 0) > 0), isTrue);
      });

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('non-desktop platform exits immediately without showing a confirmation dialog', (tester) async {
    await _withPlatform(TargetPlatform.android, () async {
      final (root, folder, _, _) = await createWorkspace(tester);
      await pumpDeskApp(tester, root: root, folder: folder);

      expect(await tester.binding.handleRequestAppExit(), ui.AppExitResponse.exit);
      expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('desktop close confirmation dialog fits phone, tablet, and desktop in light and dark themes',
      (tester) async {
    await _withPlatform(TargetPlatform.linux, () async {
      for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1440, 900)]) {
        for (final themeChoice in [ThemeChoice.light, ThemeChoice.dark]) {
          final (root, folder, _, _) = await createWorkspace(tester);
          await pumpDeskApp(tester, root: root, folder: folder, size: size, themeChoice: themeChoice);

          final exitFuture = tester.binding.handleRequestAppExit();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));

          expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsOneWidget);
          expect(tester.getSize(find.byKey(const ValueKey('exit-cancel-button'))).height, greaterThanOrEqualTo(48));
          expect(tester.getSize(find.byKey(const ValueKey('exit-confirm-button'))).height, greaterThanOrEqualTo(48));
          expect(tester.takeException(), isNull);

          await tester.tap(find.byKey(const ValueKey('exit-cancel-button')));
          await tester.pumpAndSettle();
          expect(await exitFuture, ui.AppExitResponse.cancel);
          await tester.pumpWidget(const SizedBox.shrink());
        }
      }
    });
  });
}
