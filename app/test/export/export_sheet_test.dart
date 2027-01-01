import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/export/export_sheet.dart';
import 'package:canvelis/screens/canvas_toast.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, PlatformException;
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

const _sizes = [Size(375, 740), Size(820, 1180), Size(1180, 820), Size(1440, 900)];

class _Host {
  final picks = <String>[];
  final initialDirs = <String?>[];
  final savedDirs = <String>[];
  final starts = <ExportChoice>[];
  final toasts = <(String, String?, VoidCallback?)>[];
  String? Function(String suggested) place = (_) => null;
  Future<Uint8List> Function() bytes = () async => Uint8List.fromList([1, 2, 3]);
  String? openCanvasPath;
  ExportSummary Function(ExportChoice choice) look =
      (_) => const ExportSummary(hasInk: true, pngSize: (2360, 1640));

  Future<ExportSummary> summary(ExportChoice choice) async => look(choice);

  Future<String?> pick(String suggested, ExportFormat format, {String? initialDirectory}) async {
    picks.add(suggested);
    initialDirs.add(initialDirectory);
    return place(suggested);
  }

  void toast(String message, {String? actionLabel, VoidCallback? onAction}) {
    toasts.add((message, actionLabel, onAction));
  }

  ExportJob start(ExportChoice choice) {
    starts.add(choice);
    return ExportJob(choice.format, choice.suggestedName('Diagram'), bytes(), openCanvasPath: openCanvasPath);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<_Host> open(
    WidgetTester tester, {
    Size size = const Size(1180, 820),
    bool dark = false,
    bool hasInk = true,
    bool pages = false,
    int pageCount = 1,
    ExportChoice initial = const ExportChoice(ExportFormat.png, ExportRange.screen),
    _Host? host,
    String? initialDirectory,
    ShowCanvasToast? onToast,
    ValueChanged<String>? onSavedDirectory,
    Future<bool> Function(String path)? showInFolder,
  }) async {
    final h = host ?? _Host();
    final toasts = CanvasToasts();
    addTearDown(toasts.dispose);
    if (!hasInk) h.look = (_) => const ExportSummary(hasInk: false, pngSize: (2360, 1640));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
      home: Scaffold(body: PageToastArea(toasts: toasts, child: Builder(builder: (context) => Center(child: TextButton(
        onPressed: () => showExportSheet(
          context: context,
          viewportWidth: size.width,
          canvasName: 'Diagram',
          pages: pages,
          pageCount: pageCount,
          initialChoice: initial,
          summary: h.summary,
          start: h.start,
          pickLocation: h.pick,
          initialDirectory: initialDirectory,
          onToast: onToast ?? toasts.show,
          onSavedDirectory: onSavedDirectory,
          showInFolder: showInFolder,
        ),
        child: const Text('open'),
      ))))),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return h;
  }

  Future<void> chooseFormat(WidgetTester tester, String label) async {
    await tester.tap(find.byKey(const ValueKey('export-format')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  Future<void> chooseRange(WidgetTester tester, String label) async {
    await tester.tap(find.byKey(const ValueKey('export-range')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  Future<void> finish(WidgetTester tester, {bool Function()? until}) async {
    for (var i = 0; i < 20 || i < 1000 && !(until?.call() ?? true); i++) {
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> pressExport(WidgetTester tester, {bool Function()? until}) async {
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await finish(tester, until: until);
  }

  bool Function() says(String text) => () => find.text(text).evaluate().isNotEmpty;

  FilledButton exportButton(WidgetTester tester) =>
      widgetIn<FilledButton>(tester, find.byKey(const ValueKey('export-button')));

  for (final size in _sizes) {
    for (final dark in [false, true]) {
      testWidgets('fits ${size.width.toInt()} × ${size.height.toInt()} ${dark ? 'dark' : 'light'}', (tester) async {
        await open(tester, size: size, dark: dark);
        final sheet = tester.getRect(find.byType(ExportSheet));
        if (size.width < 600) {
          expect(sheet.width, size.width, reason: 'full screen on phones');
          expect(find.byTooltip('Close'), findsOneWidget);
        } else {
          expect(sheet.width, lessThanOrEqualTo(410));
        }
        expect(find.text('Export canvas'), findsOneWidget);
        expect(find.text('Diagram.png · 2,360 × 1,640 px'), findsOneWidget);
        expect(tester.getSize(find.byKey(const ValueKey('export-button'))).height, greaterThanOrEqualTo(48));
        for (final key in ['export-format', 'export-range']) {
          expect(tester.getSize(find.byKey(ValueKey(key))).height, 28);
        }
        expect(find.bySemanticsLabel('Format'), findsOneWidget);
        expect(find.bySemanticsLabel('Range'), findsOneWidget);
        expect(exportButton(tester).onPressed, isNotNull);
      });
    }
  }

  testWidgets('offers PNG, PDF, SVG and the Canvelis file, and matching ranges per space mode', (tester) async {
    await open(tester, pages: true, pageCount: 4, initial: ExportChoice.opening(pages: true));
    await tester.tap(find.byKey(const ValueKey('export-format')));
    await tester.pumpAndSettle();
    expect(find.text('Image (PNG)'), findsWidgets);
    expect(find.text('PDF'), findsWidgets);
    expect(find.text('SVG'), findsWidgets);
    expect(find.text('Canvelis file'), findsWidgets);
    await tester.tap(find.text('Image (PNG)').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('export-range')));
    await tester.pumpAndSettle();
    expect(find.text('What’s on screen'), findsWidgets);
    expect(find.text('All pages'), findsWidgets);
    expect(find.text('Pages'), findsWidgets);
    expect(find.text('Whole canvas'), findsNothing);
    await tester.tap(find.text('What’s on screen').last);
    await tester.pumpAndSettle();
    await tester.tapAt(Offset.zero);
    await tester.pumpAndSettle();

    await open(tester, pages: false);
    await tester.tap(find.byKey(const ValueKey('export-range')));
    await tester.pumpAndSettle();
    expect(find.text('Whole canvas'), findsWidgets);
    expect(find.text('All pages'), findsNothing);
    expect(find.text('Pages'), findsNothing);
  });

  for (final size in _sizes) {
    for (final dark in [false, true]) {
      testWidgets('Pages From/To number fields fit ${size.width.toInt()} × ${size.height.toInt()} '
          '${dark ? 'dark' : 'light'} and validate', (tester) async {
        final host = await open(
          tester,
          size: size,
          dark: dark,
          pages: true,
          pageCount: 8,
          initial: ExportChoice.opening(pages: true),
        );
        await chooseRange(tester, 'Pages');
        expect(find.byKey(const ValueKey('export-page-from')), findsOneWidget);
        expect(find.byKey(const ValueKey('export-page-to')), findsOneWidget);
        expect(find.text('1 to 8'), findsOneWidget);
        expect(find.text('Diagram.pdf · 8 pages (1–8)'), findsOneWidget);
        expect(tester.getSize(find.byKey(const ValueKey('export-page-from'))).height, greaterThanOrEqualTo(48));
        expect(tester.getSize(find.byKey(const ValueKey('export-page-to'))).height, greaterThanOrEqualTo(48));

        await tester.enterText(find.byKey(const ValueKey('export-page-from')), '2');
        await tester.enterText(find.byKey(const ValueKey('export-page-to')), '4');
        await tester.pumpAndSettle();
        expect(find.text('Diagram.pdf · 3 pages (2–4)'), findsOneWidget);
        expect(exportButton(tester).onPressed, isNotNull);

        await tester.enterText(find.byKey(const ValueKey('export-page-from')), '6');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('export-page-range-error')), findsOneWidget);
        expect(exportButton(tester).onPressed, isNull);

        await tester.enterText(find.byKey(const ValueKey('export-page-from')), '0');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('export-page-range-error')), findsOneWidget);
        expect(exportButton(tester).onPressed, isNull);

        await tester.enterText(find.byKey(const ValueKey('export-page-from')), '2');
        await tester.enterText(find.byKey(const ValueKey('export-page-to')), '9');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('export-page-range-error')), findsOneWidget);
        expect(exportButton(tester).onPressed, isNull);

        await tester.enterText(find.byKey(const ValueKey('export-page-to')), '');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('export-page-range-error')), findsOneWidget);
        expect(exportButton(tester).onPressed, isNull);

        await tester.enterText(find.byKey(const ValueKey('export-page-to')), '5');
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('export-page-range-error')), findsNothing);
        expect(find.text('Diagram.pdf · 4 pages (2–5)'), findsOneWidget);
        host.place = (_) => null;
        await pressExport(tester);
        expect(host.starts.single, const ExportChoice(ExportFormat.pdf, ExportRange.pageRange, pageFrom: 2, pageTo: 5));
      });
    }
  }

  testWidgets('a page canvas opens on PDF and All pages', (tester) async {
    final host = await open(tester, pages: true, initial: ExportChoice.opening(pages: true));
    expect(find.text('PDF'), findsOneWidget);
    expect(find.text('All pages'), findsOneWidget);
    expect(find.text('Diagram.pdf'), findsOneWidget, reason: 'no pixel size for a PDF');
    expect(exportButton(tester).onPressed, isNotNull);
    host.place = (_) => null;
    await pressExport(tester);
    expect(host.starts.single, const ExportChoice(ExportFormat.pdf, ExportRange.allPages));
  });


  const deepPdf = 'Some ink is too small to see in other apps. The Canvelis file keeps every detail.';
  const deepPng = 'Small, deep ink may not show in an image. PDF, SVG or the Canvelis file keep more detail.';
  const capped = 'The image is limited to 8,192 × 4,096 px on this device.';

  _Host deepHost({bool limited = false}) => _Host()
    ..look = (choice) => ExportSummary(
      hasInk: true,
      deepInk: 3,
      pngSize: limited ? (8192, 4096) : (2360, 1640),
      pngLimited: limited && choice.range != ExportRange.screen,
    );

  for (final size in _sizes) {
    for (final dark in [false, true]) {
      testWidgets('the deep ink note and its button fit ${size.width.toInt()} × ${size.height.toInt()} '
          '${dark ? 'dark' : 'light'}', (tester) async {
        await open(tester, size: size, dark: dark, host: deepHost(),
          initial: const ExportChoice(ExportFormat.pdf, ExportRange.wholeCanvas));
        expect(find.text(deepPdf), findsOneWidget);
        final button = find.byKey(const ValueKey('export-use-canvelis'));
        expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
        expect(tester.getRect(button).right, lessThanOrEqualTo(size.width));
        expect(tester.getRect(find.byKey(const ValueKey('export-note'))).width,
          lessThanOrEqualTo(tester.getRect(find.byType(ExportSheet)).width));

        await chooseFormat(tester, 'Image (PNG)');
        expect(find.text(deepPng), findsOneWidget);
        expect(find.byKey(const ValueKey('export-use-canvelis')), findsNothing);
      });
    }
  }

  testWidgets('Use Canvelis file switches the format and the note goes away', (tester) async {
    await open(tester, host: deepHost(), initial: const ExportChoice(ExportFormat.pdf, ExportRange.screen));
    expect(find.text(deepPdf), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Some ink is too small')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('export-use-canvelis')));
    await tester.pumpAndSettle();
    expect(find.text('Canvelis file'), findsOneWidget);
    expect(find.text(deepPdf), findsNothing);
    expect(find.byKey(const ValueKey('export-range')), findsNothing);
    expect(find.text('Diagram.cnvl'), findsOneWidget);
  });

  for (final size in _sizes) {
    testWidgets('deep image and floating warnings fit at ${size.width.toInt()} px', (tester) async {
      final host = _Host()..look = (_) => const ExportSummary(
        hasInk: true,
        deepInk: 1,
        hasDeepEmbed: true,
        floatingLeftOut: 1,
      );
      await open(tester, size: size, host: host, initial: const ExportChoice(ExportFormat.pdf, ExportRange.screen));
      expect(find.text(
        'Some ink or images are too small to see in other apps. The Canvelis file keeps every detail.',
      ), findsOneWidget);
      expect(find.text("1 floating embed won't be in this file. Pin it to include it."), findsOneWidget);
      expect(find.byKey(const ValueKey('export-use-canvelis')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the screen image of deep ink says nothing; other ranges warn', (tester) async {
    await open(tester, host: deepHost());
    expect(find.byKey(const ValueKey('export-note')), findsNothing);
    await chooseRange(tester, 'Whole canvas');
    expect(find.text(deepPng), findsOneWidget);
  });

  testWidgets('a capped image says so with its size', (tester) async {
    for (final size in _sizes) {
      await open(tester, size: size, host: deepHost(limited: true),
        initial: const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas));
      expect(find.text(capped), findsOneWidget);
      expect(find.text('Diagram.png · 8,192 × 4,096 px'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('the file line waits for the survey and follows each choice', (tester) async {
    final asked = <ExportChoice>[];
    final host = _Host()
      ..look = (choice) {
        asked.add(choice);
        return ExportSummary(hasInk: true, pngSize: choice.range == ExportRange.screen ? (2360, 1640) : (4000, 3000));
      };
    await open(tester, host: host);
    expect(find.text('Diagram.png · 2,360 × 1,640 px'), findsOneWidget);
    await chooseRange(tester, 'Whole canvas');
    expect(find.text('Diagram.png · 4,000 × 3,000 px'), findsOneWidget);
    expect(asked.last, const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas));
  });

  testWidgets('Canvelis file shows no range and no pixel size', (tester) async {
    await open(tester);
    await chooseFormat(tester, 'Canvelis file');
    expect(find.byKey(const ValueKey('export-range')), findsNothing);
    expect(find.text('Diagram.cnvl'), findsOneWidget);
  });

  testWidgets('an empty screen says so and cannot be exported', (tester) async {
    await open(tester, hasInk: false);
    expect(find.text('Nothing to export here yet'), findsOneWidget);
    expect(exportButton(tester).onPressed, isNull);
    await chooseFormat(tester, 'Canvelis file');
    expect(find.text('Nothing to export here yet'), findsOneWidget, reason: 'an empty infinite canvas');
  });

  testWidgets('a Canvelis file of a page canvas with no ink still exports its pages', (tester) async {
    await open(tester, pages: true, hasInk: false);
    expect(find.text('Nothing to export here yet'), findsOneWidget);
    await chooseRange(tester, 'All pages');
    expect(find.text('Nothing to export here yet'), findsNothing, reason: 'empty pages still export');
    expect(exportButton(tester).onPressed, isNotNull);
    await chooseFormat(tester, 'Canvelis file');
    expect(find.text('Nothing to export here yet'), findsNothing);
    expect(exportButton(tester).onPressed, isNotNull);
  });

  testWidgets('a closed save picker ends quietly', (tester) async {
    final host = await open(tester);
    await pressExport(tester);
    expect(host.picks, ['Diagram.png']);
    expect(find.byType(ExportSheet), findsNothing);
    expect(find.byType(CanvasToast), findsNothing);
  });

  group('writes', () {
    late Directory root;
    setUp(() async => root = await Directory.systemTemp.createTemp('canvelis-sheet-'));
    tearDown(() async {
      await Process.run('chmod', ['-R', 'u+w', root.path]);
      await root.delete(recursive: true);
    });

    testWidgets('a saved export closes the sheet and names the file', (tester) async {
      final host = _Host()..place = (name) => '${root.path}/Picked.png';
      await open(tester, host: host);
      await pressExport(tester, until: says('Exported Picked.png'));
      expect(find.byType(ExportSheet), findsNothing);
      expect(find.text('Exported Picked.png'), findsOneWidget);
      expect(File('${root.path}/Picked.png').readAsBytesSync(), [1, 2, 3]);
      expect(host.starts.single, const ExportChoice(ExportFormat.png, ExportRange.screen));
    });

    testWidgets('a read-only folder fails with the reason and Try again writes the same content', (tester) async {
      final locked = Directory('${root.path}/locked')..createSync();
      Process.runSync('chmod', ['a-w', locked.path]);
      var made = 0;
      final host = _Host()
        ..place = ((name) => '${locked.path}/$name')
        ..bytes = () async {
          made++;
          return Uint8List.fromList([7]);
        };
      await open(tester, host: host);
      await pressExport(tester, until: says('Diagram.png was not saved. You do not have permission to save there.'));
      expect(find.text('Diagram.png was not saved. You do not have permission to save there.'), findsOneWidget);
      expect(locked.listSync(), isEmpty, reason: 'no partial or temporary file');

      host.place = (name) => '${root.path}/$name';
      await tester.tap(find.text('Try again'));
      await finish(tester, until: says('Exported Diagram.png'));
      expect(find.text('Exported Diagram.png'), findsOneWidget);
      expect(File('${root.path}/Diagram.png').readAsBytesSync(), [7]);
      expect(made, 1, reason: 'Try again reuses the content taken when Export was pressed');
    }, skip: !Platform.isLinux);

    testWidgets('the open canvas is never written over', (tester) async {
      final canvas = File('${root.path}/Diagram.cnvl')..writeAsBytesSync([9, 9, 9]);
      final host = _Host()
        ..place = ((_) => canvas.path)
        ..openCanvasPath = canvas.path;
      await open(tester, host: host);
      await chooseFormat(tester, 'Canvelis file');
      await pressExport(tester, until: says('Diagram.cnvl was not saved. Choose a different file name.'));
      expect(find.text('Diagram.cnvl was not saved. Choose a different file name.'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(canvas.readAsBytesSync(), [9, 9, 9]);
      expect(root.listSync().length, 1);
    });

    testWidgets('a failed picker call leaves the sheet and Try again can reopen the picker', (tester) async {
      final host = _Host()..place = (_) => throw PlatformException(code: 'picker-unavailable');
      await open(tester, host: host);
      await pressExport(tester, until: says('Diagram.png was not saved.'));
      expect(find.byType(ExportSheet), findsNothing);
      expect(find.text('Diagram.png was not saved.'), findsOneWidget);
      expect(root.listSync(), isEmpty);

      host.place = (name) => '${root.path}/$name';
      await tester.tap(find.text('Try again'));
      await finish(tester, until: says('Exported Diagram.png'));
      expect(find.text('Exported Diagram.png'), findsOneWidget);
      expect(host.starts, hasLength(1));
    });

    testWidgets('a failure to make the file says it was not saved', (tester) async {
      final host = _Host()
        ..place = ((name) => '${root.path}/$name')
        ..bytes = () => Future.error(StateError('no image'));
      await open(tester, host: host);
      await pressExport(tester, until: says('Diagram.png was not saved.'));
      expect(find.text('Diagram.png was not saved.'), findsOneWidget);
      expect(root.listSync(), isEmpty);
    });
  });

  testWidgets('a slow export shows progress after a second and Cancel writes nothing', (tester) async {
    final root = Directory.systemTemp.createTempSync('canvelis-cancel-');
    addTearDown(() => root.deleteSync(recursive: true));
    final never = Completer<Uint8List>();
    final host = _Host()
      ..place = ((name) => '${root.path}/$name')
      ..bytes = () => never.future;
    await open(tester, host: host);
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await tester.pump();
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(exportButton(tester).onPressed, isNull, reason: 'one export at a time');
    await tester.tapAt(const Offset(5, 5));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Exporting Diagram.png…'), findsOneWidget);
    expect(find.bySemanticsLabel('Export progress'), findsOneWidget);
    expect(find.byKey(const ValueKey('export-button')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('export-cancel')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ExportSheet), findsNothing);
    expect(find.text('Export cancelled'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    never.complete(Uint8List.fromList([1]));
    await finish(tester);
    expect(root.listSync(), isEmpty);
  });

  group('toast callback and initialDirectory forwarding', () {
    late Directory root;
    setUp(() async => root = await Directory.systemTemp.createTemp('canvelis-sheet-toast-'));
    tearDown(() async => root.delete(recursive: true));

    testWidgets('routes saved, failed with Try again, and cancelled through onToast',
        (tester) async {
      final sub = Directory('${root.path}/exports')..createSync();
      final host = _Host()..place = (name) => '${sub.path}/$name';
      final expectedFolderAction =
          (Platform.isLinux || Platform.isWindows || Platform.isMacOS) ? 'Show in folder' : null;
      final revealedPaths = <String>[];
      await open(
        tester,
        host: host,
        initialDirectory: root.path,
        onToast: host.toast,
        onSavedDirectory: host.savedDirs.add,
        showInFolder: (path) async {
          revealedPaths.add(path);
          return true;
        },
      );
      await pressExport(tester, until: () => host.toasts.isNotEmpty);
      expect(find.byType(CanvasToast), findsNothing);
      expect(host.initialDirs, [root.path]);
      expect(host.savedDirs, [sub.path]);
      expect(host.toasts.single.$1, 'Exported Diagram.png');
      expect(host.toasts.single.$2, 'Show in folder');
      host.toasts.single.$3!();
      await finish(tester, until: () => revealedPaths.isNotEmpty);
      expect(revealedPaths, ['${sub.path}/Diagram.png']);
      expect(expectedFolderAction, Platform.isLinux || Platform.isWindows || Platform.isMacOS ? 'Show in folder' : null);

      final failHost = _Host()
        ..place = ((_) => '${sub.path}/Diagram.cnvl')
        ..openCanvasPath = '${sub.path}/Diagram.cnvl';
      await open(
        tester,
        host: failHost,
        initialDirectory: sub.path,
        onToast: failHost.toast,
        onSavedDirectory: failHost.savedDirs.add,
      );
      await chooseFormat(tester, 'Canvelis file');
      await pressExport(tester, until: () => failHost.toasts.isNotEmpty);
      expect(find.byType(CanvasToast), findsNothing);
      expect(failHost.savedDirs, isEmpty);
      expect(failHost.toasts.single.$1, 'Diagram.cnvl was not saved. Choose a different file name.');
      expect(failHost.toasts.single.$2, 'Try again');

      failHost.place = (name) => '${root.path}/$name';
      failHost.toasts.single.$3!();
      await finish(tester, until: () => failHost.toasts.length > 1);
      expect(failHost.initialDirs, [sub.path, sub.path]);
      expect(failHost.savedDirs, [root.path]);
      expect(failHost.toasts.last.$1, 'Exported Diagram.cnvl');
    });

    testWidgets('omits Show in folder and directory saving for Android content URIs', (tester) async {
      final host = _Host()..toasts;
      showExportResult(
        (
          const ExportSaved('Diagram.pdf', 'content://com.android.externalstorage.documents/document/42'),
          ExportJob(ExportFormat.pdf, 'Diagram.pdf', Future.value(Uint8List.fromList([1]))),
        ),
        host.pick,
        onToast: host.toast,
        onSavedDirectory: host.savedDirs.add,
      );
      expect(host.savedDirs, isEmpty);
      expect(host.toasts.single.$1, 'Exported Diagram.pdf');
      expect(host.toasts.single.$2, isNull);
    });

    testWidgets('routes Export cancelled through onToast', (tester) async {
      final never = Completer<Uint8List>();
      final host = _Host()
        ..place = ((name) => '${root.path}/$name')
        ..bytes = () => never.future;
      await open(
        tester,
        host: host,
        onToast: host.toast,
        onSavedDirectory: host.savedDirs.add,
      );
      await tester.tap(find.byKey(const ValueKey('export-button')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(const ValueKey('export-cancel')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(CanvasToast), findsNothing);
      expect(host.savedDirs, isEmpty);
      expect(host.toasts.single.$1, 'Export cancelled');
      expect(host.toasts.single.$2, isNull);
      never.complete(Uint8List.fromList([1]));
      await finish(tester);
    });
  });
}
