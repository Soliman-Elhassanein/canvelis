import 'dart:async' show Completer, unawaited;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

Future<void> _withPlatform(TargetPlatform platform, Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = platform;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

class _StuckSettings extends SettingsStore {
  @override
  final pendingSaves = Completer<void>().future;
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
    SettingsStore? store,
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
      settingsStore: store ?? SettingsStore(directory: '${root.path}/settings'),
      previewCache: PreviewCache(cacheDirectory: '${root.path}/cache'),
      journalDirectory: '${root.path}/journal',
      trashStore: TrashStore(),
      inkLayer: false,
    ));
    await pumpUntilFound(tester, find.text('Notes'));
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

        final escapeExit = tester.binding.handleRequestAppExit();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(await escapeExit, ui.AppExitResponse.cancel);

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

  for (final drawn in [false, true]) {
    testWidgets('Linux close waits for an answer only if the canvas dialog renders, drawn $drawn', (tester) async {
      final (root, folder, _, _) = await createWorkspace(tester);
      await pumpDeskApp(tester, root: root, folder: folder);
      await tester.tap(find.text('Notes').first);
      await pumpUntilFound(tester, find.byType(CanvasScreen));
      var flushes = 0;
      tester.widget<CanvasScreen>(find.byType(CanvasScreen)).onRegisterQuitFlush!(() async {
        flushes++;
      });
      ui.AppExitResponse? response;
      unawaited(tester.binding.handleRequestAppExit().then((value) => response = value));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('exit-confirm-dialog')), findsOneWidget);
      final frame = tester.platformDispatcher.frameData.frameNumber;
      tester.platformDispatcher.onReportTimings!([
        ui.FrameTiming(vsyncStart: 1, buildStart: 2, buildFinish: 3, rasterStart: 4,
            rasterFinish: 5, rasterFinishWallTime: 6, frameNumber: drawn ? frame : frame - 1),
      ]);
      await tester.pump(const Duration(seconds: 4));
      if (drawn) {
        expect(response, isNull);
        await tester.tap(find.byKey(const ValueKey('exit-cancel-button')));
        await tester.pumpAndSettle();
        expect(response, ui.AppExitResponse.cancel);
        expect(flushes, 0);
      } else {
        expect(response, ui.AppExitResponse.exit);
        expect(flushes, 1);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.linux}), skip: !Platform.isLinux);
  }

  testWidgets('a stalled canvas flush cannot keep a confirmed exit waiting forever', (tester) async {
    final (root, folder, _, _) = await createWorkspace(tester);
    await pumpDeskApp(tester, root: root, folder: folder);
    await tester.tap(find.text('Notes').first);
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    final canvas = tester.widget<CanvasScreen>(find.byType(CanvasScreen));
    var flushing = false;
    canvas.onRegisterQuitFlush!(() {
      flushing = true;
      return Completer<void>().future;
    });
    ui.AppExitResponse? response;
    unawaited(tester.binding.handleRequestAppExit().then((value) => response = value));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const ValueKey('exit-confirm-button')));
    await tester.pump();
    expect(flushing, isTrue);
    await tester.pump(const Duration(milliseconds: 6500));
    expect(response, isNull);
    await tester.pump(const Duration(milliseconds: 1500));
    expect(response, ui.AppExitResponse.exit);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.linux}));

  testWidgets('a stalled settings write cannot prevent Linux quit', (tester) async {
    final (root, folder, _, _) = await createWorkspace(tester);
    await pumpDeskApp(tester, root: root, folder: folder, store: _StuckSettings());
    ui.AppExitResponse? response;
    unawaited(tester.binding.handleRequestAppExit().then((value) => response = value));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('exit-confirm-button')));
    await tester.pump();
    expect(response, isNull);
    await tester.pump(const Duration(seconds: 1));
    expect(response, ui.AppExitResponse.exit);
  }, variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.linux}), skip: !Platform.isLinux);

  testWidgets('Linux quit saves a changed setting and pending pen choice', (tester) async {
    final (root, folder, _, _) = await createWorkspace(tester);
    await pumpDeskApp(tester, root: root, folder: folder);
    await tester.tap(find.text('Notes').first);
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await tester.tap(find.byTooltip('Hide minimap'));
    await tester.pump();
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('1.5 px'));
    final exit = tester.binding.handleRequestAppExit();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const ValueKey('exit-confirm-button')));
    ui.AppExitResponse? response;
    unawaited(exit.then((value) => response = value));
    await pumpUntil(tester, () => response != null);
    expect(response, ui.AppExitResponse.exit);
    final saved = await tester.runAsync(() => SettingsStore(directory: '${root.path}/settings').load());
    expect((saved!.minimapVisible, saved.penWidth), (false, 1.5));
  }, variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.linux}), skip: !Platform.isLinux);

  testWidgets('on a canvas Cancel keeps ink unsaved and open, while Close saves before exiting', (tester) async {
    await _withPlatform(TargetPlatform.linux, () async {
      final (root, folder, canvasPath, initialBytes) = await createWorkspace(tester);
      await pumpDeskApp(tester, root: root, folder: folder);

      await tester.tap(find.text('Notes').first);
      await pumpUntilFound(tester, find.byType(CanvasScreen));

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
      await pumpUntil(tester, () => confirmed != null);
      expect(confirmed, ui.AppExitResponse.exit);
      await tester.runAsync(() async {
        final savedBytes = await File(canvasPath).readAsBytes();
        expect(await core.openDocument(bytes: savedBytes), isNotNull);
        core.invalidateTiles();
        final frame = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.from(16_667));
        expect(frame.tiles.any((t) => (t.changedMesh?.outlinePoints.length ?? 0) > 0), isTrue);
      });

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('opening another canvas first lets the open one finish as on quitting, and quitting then saves the new one', (tester) async {
    await _withPlatform(TargetPlatform.linux, () async {
      final (root, folder, canvasPath, initialBytes) = await createWorkspace(tester);
      final other = '${folder.path}/Other.cnvl';
      File(other).writeAsBytesSync(initialBytes, flush: true);
      await pumpDeskApp(tester, root: root, folder: folder);
      await tester.tap(find.text('Notes').first);
      await pumpUntilFound(tester, find.byType(CanvasScreen));

      String? openPath() => tester.widgetList<CanvasScreen>(find.byType(CanvasScreen)).last.canvasPath;
      final first = tester.widget<CanvasScreen>(find.byType(CanvasScreen));
      final finished = <String?>[];
      first.onRegisterQuitFlush!(() async => finished.add(openPath()));
      unawaited(first.onOpenPath!(other));
      await pumpUntil(tester, () => openPath() == other);
      expect(finished, [canvasPath]);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(CanvasScreen), findsOneWidget);

      final gesture = await tester.startGesture(const Offset(300, 320), kind: PointerDeviceKind.mouse);
      await gesture.moveTo(const Offset(420, 380));
      await gesture.up();
      expect(File(other).readAsBytesSync(), initialBytes);
      ui.AppExitResponse? response;
      unawaited(tester.binding.handleRequestAppExit().then((value) => response = value));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byKey(const ValueKey('exit-confirm-button')));
      await pumpUntil(tester, () => response != null);
      expect(File(other).readAsBytesSync(), isNot(initialBytes));
      expect(finished, [canvasPath]);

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
