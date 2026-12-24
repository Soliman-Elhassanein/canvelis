import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/adapters/pdf_worker.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pdfium.dart';

const desktop = Size(1200, 800);

late Directory folder;

void setUpPdfWindows() {
  setUpAll(() async {
    pdfiumPath = testPdfium;
    await RustLib.init();
  });
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    folder = Directory.systemTemp.createTempSync('canvelis-pdf-window');
    Directory('${folder.path}/PDFs').createSync();
    for (final name in ['outline', 'reading']) {
      File('test/fixtures/pdf/$name.pdf').copySync('${folder.path}/PDFs/$name.pdf');
    }
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);
  });
  tearDown(() => folder.deleteSync(recursive: true));
}

Object? _nothing() => null;

Future<void> wait(WidgetTester tester, [int turns = 20]) async {
  for (var i = 0; i < turns; i++) {
    var pdfJobsDone = false;
    unawaited(PdfWorker.shared.run(_nothing).then((_) => pdfJobsDone = true));
    for (var tries = 0; tries < 2000 && !pdfJobsDone; tries++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(pdfJobsDone, isTrue, reason: 'waited 20 s for the PDF jobs');
  }
}

int add({String link = 'outline.pdf', List<(int, int)> pages = const [(2, 5)]}) => core.addPdf(
    name: 'Outline', original: false, link: link, pages: pages, rect: [300, 150, 540, 500])!;

Future<void> open(WidgetTester tester, {Size size = desktop, double uiScale = 1, VoidCallback? onBack}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: CanvelisTheme.light(),
    builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!),
    home: CanvasScreen(inkLayer: false, onBack: onBack, settings: DeviceSettings(canvasFolder: folder.path)),
  ));
  await wait(tester);
}

Future<void> close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await wait(tester, 5);
}

Finder window(int id) => find.byKey(ValueKey('floating-picture-$id'));

Future<void> wheel(WidgetTester tester, Offset at, double by) async {
  final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(at);
  await tester.sendEventToBinding(mouse.scroll(Offset(0, by)));
  await wait(tester);
}

File file([String name = 'reading']) => File('${folder.path}/PDFs/$name.pdf');

Future<List<PdfMark>> marksIn(WidgetTester tester, int page) async {
  final copy = file().copySync('${folder.path}/copy.pdf').path;
  Future<List<PdfMark>> read() async {
    await openPdf(copy);
    final marks = await readPdfMarks(copy, [page]);
    await closePdf(copy);
    return marks.single;
  }

  List<PdfMark>? marks;
  unawaited(read().then((found) => marks = found));
  for (var i = 0; i < 500 && marks == null; i++) {
    await wait(tester, 1);
  }
  return marks!;
}

Future<void> selectSome(WidgetTester tester, Rect page) async {
  await tester.dragFrom(page.topLeft + const Offset(60, 40), const Offset(300, 60), kind: PointerDeviceKind.mouse);
  await wait(tester);
}

Future<void> undo(WidgetTester tester, {bool redo = false}) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (redo) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
  if (redo) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await wait(tester);
}
