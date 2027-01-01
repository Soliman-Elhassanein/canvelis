import 'dart:io';

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:canvelis/embeds/pdf_import.dart';
import 'package:canvelis/embeds/pdf_sheet.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/pdf_links.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdfium.dart';
import '../../support/pump.dart';

const _sizes = [Size(375, 740), Size(820, 1180), Size(1440, 900)];
const PdfBook _book = (
  pageCount: 236,
  signed: false, headings: [
    (depth: 0, title: 'Why data gets lost', page: 0, midPage: false),
    (depth: 0, title: 'Caches', page: 61, midPage: false),
    (depth: 1, title: 'Reading ahead', page: 61, midPage: false),
    (depth: 1, title: 'Choosing what to evict', page: 74, midPage: false),
    (depth: 0, title: 'Logs', page: 99, midPage: false),
  ],
);

final _add = find.byKey(const ValueKey('pdf-add'));

class _Engine extends RustEngine {
  _Engine(this.left);

  final int left;

  @override
  int embedsLeft() => left;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await RustLib.init();
    pdfiumPath = testPdfium;
  });

  Future<void> host(WidgetTester tester, Size size, Future<void> Function(BuildContext context) open,
      {bool dark = false, double textScale = 1}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(body: Builder(
        builder: (context) => TextButton(onPressed: () => open(context), child: const Text('open')),
      )),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<List<PdfChoice>> sheet(WidgetTester tester, {Size size = const Size(1440, 900), bool dark = false,
      double textScale = 1, PdfBook book = _book, bool mayEdit = true, Future<void>? copying}) async {
    final added = <PdfChoice>[];
    await host(tester, size, dark: dark, textScale: textScale, (context) => showPdfSheet(
      context: context,
      fileName: 'How storage works.pdf',
      bytes: 18 << 20,
      book: book,
      mayEdit: mayEdit,
      onAdd: (choice) async {
        added.add(choice);
        await copying;
      },
    ));
    return added;
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  bool mayAdd(WidgetTester tester) => widgetIn<FilledButton>(tester, _add).onPressed != null;

  for (final size in _sizes) {
    testWidgets('fits ${size.width.toInt()} × ${size.height.toInt()} in every choice', (tester) async {
      for (final (dark, scale) in [(false, 1.0), (true, 1.0), (false, 1.6)]) {
        await sheet(tester, size: size, dark: dark, textScale: scale);
        expect(tester.getSize(find.byType(PdfSheet)).width, size.width < 600 ? size.width : 430);
        expect(find.byTooltip('Close'), size.width < 600 ? findsOneWidget : findsNothing);
        for (final show in ['Whole PDF', 'Chapters', 'Page range']) {
          await tap(tester, find.text(show));
          if (show == 'Chapters') {
            final list = find.byKey(const ValueKey('pdf-chapters'));
            final panel = find.ancestor(of: list, matching: find.byType(Container)).first;
            final background = (tester.widget<Container>(panel).decoration! as BoxDecoration).color!;
            void readable(Color foreground, Color ground) {
              final light = [foreground.computeLuminance(), ground.computeLuminance()]..sort();
              expect((light.last + 0.05) / (light.first + 0.05), greaterThanOrEqualTo(4.5));
            }

            readable(tester.widget<Text>(find.text('Caches')).style!.color!, background);
            readable(tester.widget<Text>(find.text('62–99')).style!.color!, background);
            readable(tester.widget<Icon>(find.byIcon(Icons.chevron_right)).color!, background);
            Icon marker(IconData icon) => tester.widget<Icon>(find.descendant(of: list, matching: find.byIcon(icon)).first);
            readable(marker(Icons.circle_outlined).color!, background);
            await tester.ensureVisible(find.text('Caches'));
            await tester.pumpAndSettle();
            await tap(tester, find.text('Caches'));
            readable(marker(Icons.circle).color!, background);
          }
          expect(tester.takeException(), isNull);
          expect(tester.getSize(_add).height, greaterThanOrEqualTo(48));
        }
        await tester.pumpWidget(const SizedBox());
      }
    });
  }

  testWidgets('a copy of the whole PDF is chosen at first', (tester) async {
    final added = await sheet(tester);
    expect(find.text('236 pages · 18 MB'), findsOneWidget);
    expect(find.textContaining('The file you picked never changes.'), findsOneWidget);
    await tap(tester, _add);
    expect(added.single.original, isFalse);
    expect(added.single.pages, [(first: 0, count: 236)]);
    expect(find.byType(PdfSheet), findsNothing);
  });

  testWidgets('chapters are selected whole or part by part', (tester) async {
    final added = await sheet(tester);
    await tap(tester, find.text('Chapters'));
    expect(find.text('Pick at least one chapter'), findsOneWidget);
    expect(mayAdd(tester), isFalse);
    expect(find.text('Reading ahead'), findsNothing);
    await tap(tester, find.text('Caches'));
    expect(find.text('1 chapter · 38 pages'), findsOneWidget);
    await tap(tester, find.byTooltip('Show parts of Caches'));
    await tap(tester, find.text('Reading ahead'));
    expect(find.text('1 chapter · 25 pages'), findsOneWidget);
    expect(find.byIcon(Icons.contrast), findsOneWidget);
    expect(
      tester.getSemantics(find.bySemanticsLabel('Caches, pages 62–99')),
      isSemantics(isCheckStateMixed: true, hasTapAction: true),
    );
    await tap(tester, find.text('Edit the original'));
    await tap(tester, _add);
    expect(added.single.original, isTrue);
    expect(added.single.pages, [(first: 74, count: 25)]);
  });

  testWidgets('a page range outside the PDF cannot be added', (tester) async {
    final added = await sheet(tester);
    await tap(tester, find.text('Page range'));
    await tester.enterText(find.byKey(const ValueKey('pdf-page-from')), '75');
    await tester.enterText(find.byKey(const ValueKey('pdf-page-to')), '237');
    await tester.pump();
    expect(find.text('Enter pages from 1 to 236'), findsOneWidget);
    expect(mayAdd(tester), isFalse);
    await tester.enterText(find.byKey(const ValueKey('pdf-page-to')), '100');
    await tester.pump();
    expect(find.text('26 pages (75–100)'), findsOneWidget);
    await tap(tester, _add);
    expect(added.single.pages, [(first: 74, count: 26)]);
  });

  testWidgets('a signed PDF warns before its original is marked', (tester) async {
    await sheet(tester, book: (pageCount: 1, headings: const [], signed: true));
    expect(find.textContaining('This PDF is signed'), findsNothing);
    await tap(tester, find.text('Edit the original'));
    expect(find.textContaining('This PDF is signed'), findsOneWidget);
  });

  testWidgets('choices that cannot be used are not shown', (tester) async {
    await sheet(tester, book: (pageCount: 1, headings: const [], signed: false), mayEdit: false);
    expect(find.text('Chapters'), findsNothing);
    expect(find.text('Edit the original'), findsNothing);
    expect(find.textContaining('only add a copy'), findsOneWidget);
    expect(find.text('Page range'), findsOneWidget);
  });

  testWidgets('the sheet stays until the copy is done', (tester) async {
    final copying = Future<void>.delayed(const Duration(seconds: 2));
    await sheet(tester, copying: copying);
    await tester.tap(_add);
    await tester.pump();
    expect(find.text('Copying…'), findsOneWidget);
    expect(mayAdd(tester), isFalse);
    await tester.tapAt(Offset.zero);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(PdfSheet), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(PdfSheet), findsNothing);
  });

  group('import', () {
    late Directory folder;
    late List<String> toasts;
    late int added;

    setUp(() {
      folder = Directory.systemTemp.createTempSync('canvelis-pdf-import');
      toasts = [];
      core.loadScene(seed: BigInt.zero, strokes: 0);
    });
    tearDown(() => folder.deleteSync(recursive: true));

    Future<void> start(WidgetTester tester, String? picked, {int left = 200}) async {
      const channel = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => picked == null ? null : [picked]);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final engine = _Engine(left);
      added = 0;
      await host(tester, const Size(1440, 900), (context) => PdfImport(
        engine: engine,
        controller: CanvasController(engine),
        context: () => context,
        alive: () => true,
        toast: (message, {actionLabel, onAction}) => toasts.add(message),
        area: () => const Rect.fromLTWH(0, 80, 1440, 720),
        phone: () => false,
        remember: (path, password) {},
        added: () => added++,
        links: PdfLinks(folder.path, '${folder.path}/Term/Notes.cnvl'),
      ).start('${folder.path}/PDFs'));
    }

    testWidgets('Edit the original saves a relative path and keeps the exact selection after reopening', (tester) async {
      final books = Directory('${folder.path}/Books')..createSync();
      final selected = File('test/fixtures/pdf/outline.pdf').copySync('${books.path}/Book X.pdf');
      await start(tester, selected.path);
      await pumpUntilFound(tester, find.text('Book X.pdf'));
      await tap(tester, find.text('Edit the original'));
      await tester.tap(_add);
      await pumpUntilGone(tester, find.byType(PdfSheet));
      final bytes = await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 3)));
      await tester.runAsync(() => core.openDocument(bytes: bytes!));
      final embed = core.pdfEmbed(id: core.listEmbeds().single.id)!;
      expect(embed.original, isTrue);
      expect(embed.link, '../Books/Book X.pdf');
      expect(Directory('${folder.path}/PDFs').existsSync(), isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('puts a copy in the PDFs folder and the PDF on the canvas, once per book', (tester) async {
      for (var i = 0; i < 2; i++) {
        await start(tester, 'test/fixtures/pdf/outline.pdf');
        await pumpUntilFound(tester, find.text('outline.pdf'));
        await tester.tap(_add);
        await pumpUntilGone(tester, find.byType(PdfSheet));
      }
      expect((toasts.length, added), (0, 1), reason: 'the canvas is told of the PDF');
      final copies = Directory('${folder.path}/PDFs').listSync();
      expect(File(copies.single.path).readAsBytesSync(), File('test/fixtures/pdf/outline.pdf').readAsBytesSync());
      expect(core.embedsLeft(), 198);
      core.undo();
      expect(core.embedsLeft(), 199);
    });

    testWidgets('says why a PDF was not added and leaves nothing behind', (tester) async {
      final password = find.byKey(const ValueKey('pdf-password'));
      final sheet = find.byType(PdfSheet);
      Future<void> toast(String text) async {
        await pumpUntil(tester, () => toasts.isNotEmpty);
        expect(toasts.removeLast(), contains(text));
      }

      await start(tester, null);
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(toasts, isEmpty);
      await start(tester, 'test/fixtures/pdf/locked_aes.pdf');
      await pumpUntilFound(tester, password);
      for (final (typed, next) in [('wrong', find.text("That password didn't work.")), ('open', sheet)]) {
        await tester.enterText(password, typed);
        await tester.tap(find.text('Open'));
        await pumpUntilFound(tester, next);
        expect(sheet, next == sheet ? findsOneWidget : findsNothing);
      }
      Navigator.of(tester.element(sheet)).pop();
      await pumpUntilGone(tester, sheet);
      await start(tester, 'pubspec.yaml');
      await toast('may be damaged');
      await start(tester, 'test/fixtures/pdf/outline.pdf', left: 0);
      await toast('200 embeds');
      File('${folder.path}/PDFs').writeAsStringSync('in the way');
      await start(tester, 'test/fixtures/pdf/outline.pdf');
      await pumpUntilFound(tester, sheet);
      await tester.tap(_add);
      await toast("couldn't save a copy");
      expect(core.embedsLeft(), 200);
    });
  });

  testWidgets('the More options menu offers Add PDF once there is a Canvelis folder', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(inkLayer: false, settings: DeviceSettings(canvasFolder: '/canvases')),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pump();
    expect(find.text('Add PDF'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test('a new window sits in the middle of the free area and never outgrows it', () {
    expect(pdfWindowRect(const Rect.fromLTWH(0, 80, 1440, 720), phone: false), const Rect.fromLTWH(450, 190, 540, 500));
    expect(pdfWindowRect(const Rect.fromLTWH(10, 80, 355, 400), phone: true), const Rect.fromLTWH(10, 80, 355, 400));
  });
}
