import 'dart:io';

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pdfium.dart';
import '../support/pills.dart';
import '../support/web_pages.dart' show FakePage, webPicturePng;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory folder;

  setUpAll(() async {
    pdfiumPath = testPdfium;
    await RustLib.init();
  });

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    folder = Directory.systemTemp.createTempSync('canvelis-embed-labels-');
    Directory('${folder.path}/PDFs').createSync();
    File('test/fixtures/pdf/outline.pdf').copySync('${folder.path}/PDFs/outline.pdf');
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  tearDown(() => folder.deleteSync(recursive: true));

  Future<SemanticsHandle> openCanvas(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        settings: DeviceSettings(
          canvasFolder: folder.path,
          penPopupShown: true,
          seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
        ),
        startPage: (address) => FakePage.at(address),
      ),
    ));
    await tester.pump();
    return semantics;
  }

  Future<void> closeCanvas(WidgetTester tester, SemanticsHandle semantics) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4));
    semantics.dispose();
  }

  Future<void> closeSettings(WidgetTester tester, int id) async {
    await tester.tap(find.descendant(of: pillOf(id), matching: find.byIcon(Icons.more_horiz)));
    await settlePill(tester);
    expect(find.byType(MenuItemButton), findsNothing);
  }

  Future<void> openCommandBar(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
  }

  Future<void> closeCommandBar(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
  }

  Future<int> addImage(WidgetTester tester) async {
    final png = (await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes()))!;
    final ticket = core.beginAddImages();
    final intake = (await tester.runAsync(() => core.intakeBytes(bytes: png, budgetLeft: core.addBudget(ticket: ticket))))!;
    return core.addImages(ticket: ticket, items: [intake.item!]).added.single;
  }

  int addPdf() {
    final pdfId = core.addPdf(
      name: 'Guide',
      original: false,
      link: 'outline.pdf',
      pages: const [(0, 1)],
      rect: const [300, 150, 300, 260],
    )!;
    expect(core.pinEmbed(id: pdfId, shown: const [300, 150, 300, 260]), isTrue);
    return pdfId;
  }

  Future<int> addWebsite(WidgetTester tester) async {
    final png = await webPicturePng(tester);
    final webId = core.addWeb(
      name: 'example.com',
      address: 'https://example.com/',
      rect: const [300, 150, 300, 260],
    )!;
    expect(core.pinWeb(id: webId, shown: const [300, 150, 300, 260], png: png), isTrue);
    return webId;
  }

  int addTextBox() {
    expect(core.startText(x: 300, y: 150), isTrue);
    return core.addStyledText(text: 'Note', color: 0xFF1B2340, size: 20, wrap: 0, width: 120, height: 32)!;
  }

  Future<void> select(WidgetTester tester, List<int> ids) async {
    core.selectEmbeds(ids: ids);
    tester.binding.handleMetricsChanged();
    await tester.pump();
    await tester.pump();
  }

  testWidgets('Delete label and Float command name an image through real selection', (tester) async {
    final semantics = await openCanvas(tester);
    final id = await addImage(tester);
    await select(tester, [id]);
    await openSettings(tester, id);
    expect(find.bySemanticsLabel('Delete 1 image'), findsOneWidget);
    await closeSettings(tester, id);
    await openCommandBar(tester);
    expect(find.text('Float on screen'), findsOneWidget);
    expect(find.text('selected image'), findsOneWidget);
    expect(find.text('selected picture'), findsNothing);
    await closeCommandBar(tester);
    await closeCanvas(tester, semantics);
  });

  testWidgets('Delete label and Float command name a PDF through real selection', (tester) async {
    final semantics = await openCanvas(tester);
    final id = addPdf();
    await select(tester, [id]);
    await openSettings(tester, id);
    expect(find.bySemanticsLabel('Delete 1 PDF'), findsOneWidget);
    await closeSettings(tester, id);
    expect(find.bySemanticsLabel('Delete 1 image'), findsNothing);
    await openCommandBar(tester);
    expect(find.text('Float on screen'), findsOneWidget);
    expect(find.text('selected PDF'), findsOneWidget);
    expect(find.text('selected picture'), findsNothing);
    await closeCommandBar(tester);
    await closeCanvas(tester, semantics);
  });

  testWidgets('Delete label and Float command name a website through real selection', (tester) async {
    final semantics = await openCanvas(tester);
    final id = await addWebsite(tester);
    await select(tester, [id]);
    await openSettings(tester, id);
    expect(find.bySemanticsLabel('Delete 1 website'), findsOneWidget);
    await closeSettings(tester, id);
    expect(find.bySemanticsLabel('Delete 1 image'), findsNothing);
    await openCommandBar(tester);
    expect(find.text('Float on screen'), findsOneWidget);
    expect(find.text('selected website'), findsOneWidget);
    expect(find.text('selected picture'), findsNothing);
    await closeCommandBar(tester);
    await closeCanvas(tester, semantics);
  });

  testWidgets('Delete label names a text box and offers Float through real selection', (tester) async {
    final semantics = await openCanvas(tester);
    final id = addTextBox();
    await select(tester, [id]);
    await openSettings(tester, id);
    expect(find.bySemanticsLabel('Delete 1 text box'), findsOneWidget);
    await closeSettings(tester, id);
    expect(find.bySemanticsLabel('Delete 1 image'), findsNothing);
    await openCommandBar(tester);
    expect(find.text('Float on screen'), findsOneWidget);
    await closeCommandBar(tester);
    await closeCanvas(tester, semantics);
  });

  testWidgets('Delete label names multiple selected embeds as items through real selection', (tester) async {
    final semantics = await openCanvas(tester);
    final imageId = await addImage(tester);
    final pdfId = addPdf();
    await select(tester, [imageId, pdfId]);
    expect(find.bySemanticsLabel('Delete 2 items'), findsOneWidget);
    await closeCanvas(tester, semantics);
  });
}
