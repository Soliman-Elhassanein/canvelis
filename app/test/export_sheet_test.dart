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
    bool screenHasInk = true,
    bool canvasHasInk = true,
    bool pages = false,
    ExportChoice initial = const ExportChoice(ExportFormat.png, ExportRange.screen),
    _Host? host,
    String? initialDirectory,
    ShowCanvasToast? onToast,
    ValueChanged<String>? onSavedDirectory,
  }) async {
    final h = host ?? _Host();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
      home: Scaffold(body: Builder(builder: (context) => Center(child: TextButton(
        onPressed: () => showExportSheet(
          context: context,
          viewportWidth: size.width,
          canvasName: 'Diagram',
          pages: pages,
          initialChoice: initial,
          pngSize: (2360, 1640),
          screenHasInk: screenHasInk,
          canvasHasInk: canvasHasInk,
          start: h.start,
          pickLocation: h.pick,
          initialDirectory: initialDirectory,
          onToast: onToast,
          onSavedDirectory: onSavedDirectory,
        ),
        child: const Text('open'),
      )))),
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

  Future<void> finish(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> pressExport(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('export-button')));
    await finish(tester);
  }

  FilledButton exportButton(WidgetTester tester) =>
      tester.widget<FilledButton>(find.byKey(const ValueKey('export-button')));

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
          expect(tester.getSize(find.byKey(ValueKey(key))).height, greaterThanOrEqualTo(48));
        }
        expect(find.bySemanticsLabel('Format'), findsOneWidget);
        expect(find.bySemanticsLabel('Range'), findsOneWidget);
        expect(exportButton(tester).onPressed, isNotNull);
      });
    }
  }

  testWidgets('offers only the formats and ranges that work today', (tester) async {
    await open(tester, pages: true);
    await tester.tap(find.byKey(const ValueKey('export-format')));
    await tester.pumpAndSettle();
    expect(find.text('Image (PNG)'), findsWidgets);
    expect(find.text('Canvelis file'), findsWidgets);
    expect(find.text('PDF'), findsNothing);
    expect(find.text('SVG'), findsNothing);
    await tester.tap(find.text('Image (PNG)').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('export-range')));
    await tester.pumpAndSettle();
    expect(find.text('What’s on screen'), findsWidgets);
    expect(find.text('All pages'), findsNothing);
    expect(find.text('Whole canvas'), findsNothing);
  });

  testWidgets('Canvelis file shows no range and no pixel size', (tester) async {
    await open(tester);
    await chooseFormat(tester, 'Canvelis file');
    expect(find.byKey(const ValueKey('export-range')), findsNothing);
    expect(find.text('Diagram.cnvl'), findsOneWidget);
  });

  testWidgets('an empty screen says so and cannot be exported', (tester) async {
    await open(tester, screenHasInk: false, canvasHasInk: false);
    expect(find.text('Nothing to export here yet'), findsOneWidget);
    expect(exportButton(tester).onPressed, isNull);
    await chooseFormat(tester, 'Canvelis file');
    expect(find.text('Nothing to export here yet'), findsOneWidget, reason: 'an empty infinite canvas');
  });

  testWidgets('a Canvelis file of a page canvas with no ink still exports its pages', (tester) async {
    await open(tester, pages: true, screenHasInk: false, canvasHasInk: false);
    expect(find.text('Nothing to export here yet'), findsOneWidget);
    await chooseFormat(tester, 'Canvelis file');
    expect(find.text('Nothing to export here yet'), findsNothing);
    expect(exportButton(tester).onPressed, isNotNull);
  });

  testWidgets('a closed save picker ends quietly', (tester) async {
    final host = await open(tester);
    await pressExport(tester);
    expect(host.picks, ['Diagram.png']);
    expect(find.byType(ExportSheet), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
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
      await pressExport(tester);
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
      await pressExport(tester);
      expect(find.text('Diagram.png was not saved. You do not have permission to save there.'), findsOneWidget);
      expect(locked.listSync(), isEmpty, reason: 'no partial or temporary file');

      host.place = (name) => '${root.path}/$name';
      await tester.tap(find.text('Try again'));
      await finish(tester);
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
      await pressExport(tester);
      expect(find.text('Diagram.cnvl was not saved. Choose a different file name.'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(canvas.readAsBytesSync(), [9, 9, 9]);
      expect(root.listSync().length, 1);
    });

    testWidgets('a failed picker call leaves the sheet and Try again can reopen the picker', (tester) async {
      final host = _Host()..place = (_) => throw PlatformException(code: 'picker-unavailable');
      await open(tester, host: host);
      await pressExport(tester);
      expect(find.byType(ExportSheet), findsNothing);
      expect(find.text('Diagram.png was not saved.'), findsOneWidget);
      expect(root.listSync(), isEmpty);

      host.place = (name) => '${root.path}/$name';
      await tester.tap(find.text('Try again'));
      await finish(tester);
      expect(find.text('Exported Diagram.png'), findsOneWidget);
      expect(host.starts, hasLength(1));
    });

    testWidgets('a failure to make the file says it was not saved', (tester) async {
      final host = _Host()
        ..place = ((name) => '${root.path}/$name')
        ..bytes = () => Future.error(StateError('no image'));
      await open(tester, host: host);
      await pressExport(tester);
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

    testWidgets('routes saved, failed with Try again, and cancelled through onToast without SnackBar',
        (tester) async {
      final sub = Directory('${root.path}/exports')..createSync();
      final host = _Host()..place = (name) => '${sub.path}/$name';
      await open(
        tester,
        host: host,
        initialDirectory: root.path,
        onToast: host.toast,
        onSavedDirectory: host.savedDirs.add,
      );
      await pressExport(tester);
      expect(find.byType(SnackBar), findsNothing);
      expect(host.initialDirs, [root.path]);
      expect(host.savedDirs, [sub.path]);
      expect(host.toasts.single.$1, 'Exported Diagram.png');
      expect(host.toasts.single.$2, isNull);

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
      await pressExport(tester);
      expect(find.byType(SnackBar), findsNothing);
      expect(failHost.savedDirs, isEmpty);
      expect(failHost.toasts.single.$1, 'Diagram.cnvl was not saved. Choose a different file name.');
      expect(failHost.toasts.single.$2, 'Try again');

      failHost.place = (name) => '${root.path}/$name';
      failHost.toasts.single.$3!();
      await finish(tester);
      expect(failHost.initialDirs, [sub.path, sub.path]);
      expect(failHost.savedDirs, [root.path]);
      expect(failHost.toasts.last.$1, 'Exported Diagram.cnvl');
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
      expect(find.byType(SnackBar), findsNothing);
      expect(host.savedDirs, isEmpty);
      expect(host.toasts.single.$1, 'Export cancelled');
      expect(host.toasts.single.$2, isNull);
      never.complete(Uint8List.fromList([1]));
      await finish(tester);
    });
  });
}
