import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/canvas_toast.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

const _sizes = [Size(375, 740), Size(820, 1180), Size(1440, 900)];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('a covered message waits for the dialog and gives way to unsaved ink', (tester) async {
    final toasts = CanvasToasts();
    addTearDown(toasts.dispose);
    var retries = 0;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(body: PageToastArea(toasts: toasts, child: const SizedBox.expand())),
    ));
    toasts.saveFailed(() => retries++);
    await tester.pump();
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(retries, 1);
    expect(find.text('Try again'), findsOneWidget);

    final context = tester.element(find.byType(PageToastArea));
    showDialog<void>(context: context, builder: (_) => const AlertDialog(title: Text('Busy')));
    await tester.pumpAndSettle();
    toasts.show('Export cancelled');
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    Navigator.pop(context);
    await tester.pumpAndSettle();
    expect(find.text('Export cancelled'), findsOneWidget);
    await tester.pump(CanvasToast.defaultDuration);
    expect(find.text('Try again'), findsOneWidget);
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pump();
    expect(find.byType(CanvasToast), findsNothing);
  });

  testWidgets('saving behind a notice clears only the warning and preserves queued updates', (tester) async {
    final toasts = CanvasToasts();
    addTearDown(toasts.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(body: PageToastArea(toasts: toasts, child: const SizedBox.expand())),
    ));
    toasts.saveFailed(() {});
    toasts.show('Export cancelled');
    toasts.show('Updated', persistent: true, enqueue: true);
    toasts.clearSaveFailure();
    await tester.pump();
    expect(find.text('Export cancelled'), findsOneWidget);
    await tester.pump(CanvasToast.defaultDuration);
    expect(find.text('Updated'), findsOneWidget);
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pump();
    expect(find.byType(CanvasToast), findsNothing);
  });

  testWidgets('A progress toast stays with Cancel and no Dismiss', (tester) async {
    var cancelled = 0;
    var dismissed = 0;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: CanvasToast(
            message: 'Adding 3 images…',
            actionLabel: 'Cancel',
            onAction: () => cancelled++,
            onDismiss: () => dismissed++,
            progress: true,
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(seconds: 30));
    expect(dismissed, 0);
    expect(find.byKey(const ValueKey('canvas-toast-progress')), findsOneWidget);
    expect(find.byKey(const ValueKey('canvas-toast-dismiss')), findsNothing);
    await tester.tap(find.text('Cancel'));
    expect((cancelled, dismissed), (1, 1));
  });

  testWidgets('CanvasToast is compact, accessible, and respects dark and light themes', (tester) async {
    for (final size in _sizes) {
      for (final dark in [false, true]) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);

        var dismissed = 0;
        var retried = 0;
        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(MaterialApp(
          theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(8),
              child: Align(
                alignment: Alignment.topLeft,
                child: CanvasToast(
                  message: 'Diagram.png was not saved. You do not have permission to save there.',
                  actionLabel: 'Try again',
                  onAction: () => retried++,
                  onDismiss: () => dismissed++,
                ),
              ),
            ),
          ),
        ));

        final rect = tester.getRect(find.byType(CanvasToast));
        expect(rect.width, lessThanOrEqualTo(CanvasToast.maxWidth));
        expect(rect.width, lessThanOrEqualTo(size.width - 16));
        expect(tester.takeException(), isNull);

        final node = tester.getSemantics(find.byType(CanvasToast));
        expect(node.flagsCollection.isLiveRegion, isTrue);

        await tester.tap(find.byKey(const ValueKey('canvas-toast-action')));
        await tester.pump();
        expect(dismissed, 1);
        expect(retried, 1);
        semantics.dispose();
      }
    }
  });

  testWidgets('CanvasToast dismisses manually and auto-dismisses after 4s or 6s with an action', (tester) async {
    var dismissed = 0;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: CanvasToast(
          message: 'Exported Notes.png',
          onDismiss: () => dismissed++,
        ),
      ),
    ));

    await tester.pump(const Duration(seconds: 3));
    expect(dismissed, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(dismissed, 1);

    dismissed = 0;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: CanvasToast(
          token: 2,
          message: 'Notes.png was not saved.',
          actionLabel: 'Try again',
          onAction: () {},
          onDismiss: () => dismissed++,
        ),
      ),
    ));

    await tester.pump(const Duration(seconds: 4));
    expect(dismissed, 0, reason: 'toast with an action stays visible longer');
    await tester.pump(const Duration(seconds: 2));
    expect(dismissed, 1);

    dismissed = 0;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: CanvasToast(
          token: 3,
          message: 'Export cancelled',
          onDismiss: () => dismissed++,
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey('canvas-toast-dismiss')));
    await tester.pump();
    expect(dismissed, 1);
  });

  group('CanvasScreen top-left toast layout', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('canvelis-toast-');
      addTearDown(() => root.delete(recursive: true));
    });

    Future<void> triggerExportToast(WidgetTester tester, Size size, {ToolPosition? toolPosition}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const SizedBox.shrink());
      core.loadScene(seed: BigInt.zero, strokes: 0);
      final canvasPath = '${root.path}/Notes.cnvl';
      File(canvasPath).writeAsBytesSync(Uint8List.fromList([1, 2, 3]));
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: CanvasScreen(
          inkLayer: false,
          title: 'Notes',
          canvasPath: canvasPath,
          settings: DeviceSettings(
            penPopupShown: true,
            defaultToolPosition: toolPosition,
            seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
          ),
          pickExportLocation: (suggested, format, {initialDirectory}) async =>
              '${root.path}/$suggested',
        ),
      ));
      await tester.pump();

      final stroke = await tester.startGesture(
        Offset(size.width * 0.65, size.height * 0.55),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await stroke.moveBy(const Offset(80, 0));
      await tester.pump();
      await stroke.up();
      await tester.pump();

      await tester.tap(find.byTooltip('More'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byKey(const ValueKey('inspector-section-view')));
      await tester.pump();
      final exportBtn = find.widgetWithText(OutlinedButton, 'Export');
      await tester.ensureVisible(exportBtn);
      await tester.pump();
      await tester.tap(exportBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await pumpUntilExportReady(tester);
      await tester.tap(find.byKey(const ValueKey('export-button')));
      await pumpUntilFound(tester, find.byType(CanvasToast));
      await tester.pump(const Duration(milliseconds: 400));
    }

    for (final size in _sizes) {
      testWidgets('sits below Back/Title pill without overlapping controls at ${size.width.toInt()}x${size.height.toInt()}',
          (tester) async {
        await triggerExportToast(tester, size);
        expect(find.byType(SnackBar), findsNothing);
        expect(find.byType(CanvasToast), findsOneWidget);
        expect(find.text('Exported Notes.png'), findsOneWidget);

        final topBar = tester.getRect(find.byType(CanvasTopBar));
        final toast = tester.getRect(find.byType(CanvasToast));
        final dock = tester.getRect(find.byType(CanvasDock));

        final settings = tester.getRect(find.byKey(const ValueKey('inspector-button')));
        expect(toast.top, settings.bottom + 8);
        expect(toast.top, topBar.bottom + 4);
        expect(toast.left, greaterThanOrEqualTo(8));
        expect(toast.width, lessThanOrEqualTo(CanvasToast.maxWidth));
        expect(toast.right, lessThanOrEqualTo(size.width - 8));
        expect(toast.overlaps(topBar), isFalse);
        expect(toast.overlaps(dock), isFalse);
        expect(toast.bottom, lessThan(dock.top));
        await tester.pumpWidget(const SizedBox.shrink());
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
    }

    testWidgets('clears left and top docks', (tester) async {
      await triggerExportToast(tester, const Size(375, 740), toolPosition: ToolPosition.left);
      var toast = tester.getRect(find.byType(CanvasToast));
      var dock = tester.getRect(find.byType(CanvasDock));
      expect(toast.overlaps(dock), isFalse, reason: 'toast clears left dock');

      for (final size in const [Size(375, 740), Size(1280, 800)]) {
        await triggerExportToast(tester, size, toolPosition: ToolPosition.top);
        toast = tester.getRect(find.byType(CanvasToast));
        dock = tester.getRect(find.byType(CanvasDock));
        expect(toast.overlaps(dock), isFalse, reason: 'toast clears top dock at $size');
        expect(toast.top, dock.bottom + 4, reason: 'toast follows the top dock at $size');
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });
}
