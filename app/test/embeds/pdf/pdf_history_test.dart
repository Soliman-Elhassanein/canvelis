import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/embeds/pdf_windows.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/settings.dart' show PdfTool;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';
import '../../support/pdf_windows.dart';

const _left = [40.0, 150.0, 400.0, 400.0];
const _right = [620.0, 150.0, 400.0, 400.0];

int _pin(List<double> at, {String link = 'reading.pdf', List<(int, int)> pages = const [(2, 7)]}) {
  final id = add(link: link, pages: pages);
  expect(core.pinEmbed(id: id, shown: at), isTrue);
  return id;
}

void _ink() {
  core.setTool(tool: core.Tool.draw);
  core.pointerDown(id: BigInt.one, x: 480, y: 700, tUs: BigInt.zero);
  for (var i = 1; i <= 8; i++) {
    core.pointerMove(id: BigInt.one, x: 480.0 + 5 * i, y: 700, tUs: BigInt.from(i * 5000));
  }
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(45000));
}

bool _mark(int id, {int page = 2, int color = 0xFFC98A00}) => core.changePdfMarks(id: id, remove: const [], add: [
  core.PdfMarkData(page: page, color: color, kind: core.PdfMarkKind.highlight,
      places: Float32List.fromList([.1, .1, .9, .6]), width: 0, text: ''),
]);

class _Pictures {
  _Pictures(this.tester, this.ids) {
    final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint)).map((paint) => paint.painter)
        .whereType<CanvasPainter>().single;
    images = (painter.presenter as FlutterPresenter).embeds;
    final draw = images.drawPdf!;
    images.drawPdf = (id, side) async {
      drawn.add(id);
      await gate?.future;
      return draw(id, side);
    };
  }

  final WidgetTester tester;
  final List<int> ids;
  late final EmbedImages images;
  final drawn = <int>[];
  final empty = <int>{};
  Completer<void>? gate;

  ui.Image? of(int id) => images.lookup(~id, 400, 1);

  Future<void> turn() async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
    await tester.pump(const Duration(milliseconds: 16));
    empty.addAll(ids.where((id) => of(id) == null));
  }

  Future<void> undo({bool redo = false}) async {
    await press(redo: redo);
    await turn();
  }

  Future<void> press({bool redo = false}) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (redo) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    if (redo) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  }

  Future<void> settle() async {
    for (var i = 0; i < 40; i++) {
      await turn();
    }
    await wait(tester, 3);
  }

  Future<Uint8List> pixels(int id) async =>
      (await tester.runAsync(() async => (await of(id)!.toByteData())!.buffer.asUint8List()))!;
}

PdfWindows _windows(RustEngine engine, EmbedImages images) => PdfWindows(
  engine: engine, controller: CanvasController(engine), images: images, folder: () => '${folder.path}/PDFs', frames: Frames(),
  press: (_, _) => PdfPress.ignore, cursor: (_) => MouseCursor.defer, pen: (_) => (color: 0, width: 1, highlighter: false),
  tool: (_) => PdfTool.select, chooseTool: (_, _) {}, saveFailed: (_, _) {}, find: (_, _) {}, cannotSpeak: () {},
);

void main() {
  setUpPdfWindows();

  testWidgets('PDF gutters and damaged cards recolour without replacing page pictures', (tester) async {
    final id = _pin(_left);
    final column = _pin(_right);
    expect(core.setPdfLength(id: column, height: 4200), isTrue);
    await open(tester);
    final pictures = _Pictures(tester, [id]);
    final images = pictures.images;
    final preview = pictures.of(id)!;
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.dark(), themeAnimationDuration: Duration.zero, builder: app.builder, home: app.home,
    ));
    await pictures.settle();
    expect(pictures.of(id), same(preview));
    expect(pictures.drawn, isEmpty);

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    images.paint(canvas, const Rect.fromLTWH(0, 0, 400, 400), ~id, damaged: false, pixelRatio: 1);
    images.paintColumn!(canvas, column, const Rect.fromLTWH(400, 0, 400, 4200), const Size(800, 400), 1);
    images.paint(canvas, const Rect.fromLTWH(800, 0, 400, 400), 1, damaged: true, pixelRatio: 1);
    final picture = recorder.endRecording();
    final pixels = (await tester.runAsync(() async {
      final image = await picture.toImage(1200, 400);
      final data = await image.toByteData();
      image.dispose();
      return data;
    }))!;
    picture.dispose();
    int rgb(int x) => pixels.getUint32((1200 * 100 + x) * 4) >> 8;
    expect(rgb(1), BrandTokens.dark.desk.toARGB32() & 0xffffff);
    expect(rgb(401), BrandTokens.dark.desk.toARGB32() & 0xffffff);
    expect(rgb(801), BrandTokens.dark.surface.toARGB32() & 0xffffff);
    await close(tester);
  });

  testWidgets('a column keeps the old page until zoom settles then replaces it', (tester) async {
    final id = _pin(_left);
    expect(core.setPdfLength(id: id, height: 4200), isTrue);
    final engine = RustEngine();
    final images = EmbedImages(engine.imageAssetBytes);
    final windows = _windows(engine, images);
    void show(double width) {
      final recorder = ui.PictureRecorder();
      images.paintColumn!(Canvas(recorder), id, Rect.fromLTWH(0, 0, width, width * 10.5), const Size(400, 200), 1);
      recorder.endRecording().dispose();
    }
    show(540);
    final reading = windows.readingOf(id)!;
    await pumpWork(tester, () => reading.drawn);
    final rasters = reading.pdf.rasters!;
    final first = rasters.whole(2, 516)!;
    expect(first.width, 516);
    show(270);
    await wait(tester, 4);
    expect(rasters.whole(2, 258), same(first));
    await tester.pump(const Duration(milliseconds: 200));
    await pumpWork(tester, () => rasters.whole(2, 258)?.width == 258);
    expect(first.debugDisposed, isTrue);
    windows.dispose();
    await wait(tester, 3);
    images.dispose();
  });

  testWidgets('column requests follow the viewport and free pictures on undo and close', (tester) async {
    final id = _pin(_left);
    expect(core.setPdfLength(id: id, height: 4200), isTrue);
    final engine = RustEngine();
    final images = EmbedImages(engine.imageAssetBytes);
    final windows = _windows(engine, images);
    void paint(double top) {
      final recorder = ui.PictureRecorder();
      images.paintColumn!(Canvas(recorder), id, Rect.fromLTWH(0, top, 400, 4200), const Size(400, 300), 1);
      recorder.endRecording().dispose();
    }
    paint(0);
    final reading = windows.readingOf(id)!;
    await pumpWork(tester, () => reading.drawn);
    final rasters = reading.pdf.rasters!;
    expect(rasters.whole(2, 1), isNotNull);
    expect(rasters.whole(6, 1), isNull);
    expect(core.changePdfMarks(id: id, remove: const [], add: [
      for (final kind in [core.PdfMarkKind.highlight, core.PdfMarkKind.highlighter, core.PdfMarkKind.pen, core.PdfMarkKind.note])
        core.PdfMarkData(page: 2, color: 0xffca8400, kind: kind, width: .01, text: 'Note',
            places: Float32List.fromList(kind == core.PdfMarkKind.note ? [.3, .2] : [.1, .1, .5, .3])),
    ]), isTrue);
    windows.followHistory();
    final scene = VelloCanvas(const Size(400, 300), 1, (_) => 1);
    images.paintColumn!(scene, id, const Rect.fromLTWH(0, 0, 400, 4200), const Size(400, 300), 1);
    expect(scene.refused, isNull);
    final marked = scene.finish()!;
    expect(marked.images, hasLength(1));
    expect(marked.points.length, greaterThan(100));
    core.undo();
    paint(-2600);
    expect(rasters.whole(2, 1), isNull);
    await pumpWork(tester, () => reading.drawn);
    expect(rasters.bytes, greaterThan(0));
    core.undo();
    windows.follow(const []);
    tester.binding.scheduleFrame();
    await tester.pump();
    await wait(tester, 3);
    expect(rasters.bytes, 0);
    core.redo();
    paint(0);
    await pumpWork(tester, () => windows.readingOf(id)!.drawn);
    windows.dispose();
    await wait(tester, 3);
    expect(rasters.bytes, 0);
    images.dispose();
  });

  testWidgets('undo and redo of ink leave the picture of every PDF alone', (tester) async {
    final ids = [_pin(_left), _pin(_right, pages: const [(4, 2)])];
    _ink();
    await open(tester);
    final pictures = _Pictures(tester, ids);
    final before = [for (final id in ids) pictures.of(id)];
    expect(before, everyElement(isNotNull));
    for (final redo in [false, true, false]) {
      await pictures.undo(redo: redo);
      await pictures.settle();
    }
    expect(pictures.empty, isEmpty);
    expect(pictures.drawn, isEmpty);
    expect([for (final id in ids) pictures.of(id)], before);
    await close(tester);
  });

  testWidgets('a mark kept in the canvas that goes shows the old picture until the new one is there', (tester) async {
    final ids = [_pin(_left), _pin(_right)];
    await open(tester);
    final pictures = _Pictures(tester, ids);
    final plain = await pictures.pixels(ids.first);
    expect(_mark(ids.first), isTrue);
    await pictures.undo();
    await pictures.undo(redo: true);
    await pictures.settle();
    expect(pictures.drawn.toSet(), {ids.first});
    final marked = await pictures.pixels(ids.first);
    expect(marked, isNot(plain));
    pictures.drawn.clear();
    pictures.gate = Completer();
    await pictures.undo();
    await pictures.settle();
    expect(pictures.drawn, [ids.first]);
    expect(await pictures.pixels(ids.first), marked);
    pictures.gate!.complete();
    await pictures.settle();
    expect(await pictures.pixels(ids.first), plain);
    expect(pictures.empty, isEmpty);
    expect(pictures.drawn, [ids.first], reason: 'the other PDF of the same file has no marks of its own');
    await close(tester);
  });

  testWidgets('several undos while a picture is drawn never empty it and end with the last state', (tester) async {
    final id = _pin(_left);
    await open(tester);
    final pictures = _Pictures(tester, [id]);
    final plain = await pictures.pixels(id);
    for (final color in [0xFFC98A00, 0xFF2266CC, 0xFF22AA44]) {
      expect(_mark(id, color: color), isTrue);
    }
    _ink();
    pictures.gate = Completer();
    for (var i = 0; i < 4; i++) {
      await pictures.undo();
    }
    pictures.gate!.complete();
    await pictures.settle();
    expect(await pictures.pixels(id), plain);
    for (var i = 0; i < 3; i++) {
      await pictures.undo(redo: true);
    }
    await pictures.settle();
    expect(await pictures.pixels(id), isNot(plain));
    expect(pictures.empty, isEmpty);
    await close(tester);
  });

  testWidgets('a mark that comes back while its PDF is still being opened is on the picture', (tester) async {
    final id = _pin(_left);
    expect(_mark(id), isTrue);
    await open(tester);
    final pictures = _Pictures(tester, [id]);
    final marked = await pictures.pixels(id);
    await tester.pump(const Duration(seconds: 3));
    await wait(tester, 2);
    await pictures.press();
    await tester.pump();
    await tester.pump();
    expect(pictures.drawn, [id]);
    await pictures.press(redo: true);
    await pictures.settle();
    expect(core.pdfMarks(id: id), hasLength(1));
    expect(await pictures.pixels(id), marked);
    await close(tester);
  });

  testWidgets('a mark that takes the place of another one of its colour renews the picture', (tester) async {
    core.PdfMarkData mark(core.PdfMarkKind kind, List<double> places) => core.PdfMarkData(page: 2, color: 0xFFC98A00,
        kind: kind, places: Float32List.fromList(places), width: kind == core.PdfMarkKind.pen ? .02 : 0,
        text: kind == core.PdfMarkKind.note ? 'a' : '');
    final id = _pin(_left);
    await open(tester);
    final pictures = _Pictures(tester, [id]);
    for (final (old, now) in [
      (mark(core.PdfMarkKind.pen, [.1, .1, .8, .1]), mark(core.PdfMarkKind.pen, [.1, .1, .8, .4])),
      (mark(core.PdfMarkKind.highlight, [.1, .1, .8, .2]), mark(core.PdfMarkKind.highlight, [.1, .1, .8, .4])),
      (mark(core.PdfMarkKind.note, [.1, .1]), mark(core.PdfMarkKind.note, [.5, .3])),
    ]) {
      expect(core.changePdfMarks(id: id, remove: const [], add: [old]), isTrue);
      expect(core.changePdfMarks(id: id, remove: const [0], add: [now]), isTrue);
      await pictures.undo();
      await pictures.undo(redo: true);
      await pictures.settle();
      final after = await pictures.pixels(id);
      await pictures.undo();
      await pictures.settle();
      expect(await pictures.pixels(id), isNot(after), reason: '${old.kind}');
      await pictures.undo();
      await pictures.settle();
    }
    await close(tester);
  });

  testWidgets('a file opened again gives every PDF of it a new picture', (tester) async {
    final id = _pin(_left);
    final engine = RustEngine();
    final images = EmbedImages(engine.imageAssetBytes);
    final windows = _windows(engine, images);
    images.lookup(~id, 400, 1);
    await pumpWork(tester, () => images.has(~id));
    windows.redrawLater(id);
    expect(images.has(~id), isTrue);
    windows.restart('${folder.path}/PDFs/reading.pdf');
    expect(images.has(~id), isFalse);
    expect(images.lookup(~id, 400, 1), isNotNull);
    await pumpWork(tester, () => images.has(~id));
    windows.dispose();
    await wait(tester, 5);
    images.dispose();
  });

  testWidgets('undo of a deleted PDF shows its picture at once', (tester) async {
    final ids = [_pin(_left), _pin(_right)];
    await open(tester);
    final pictures = _Pictures(tester, ids);
    expect(core.deleteEmbed(id: ids.first), isTrue);
    await pictures.undo();
    await pictures.undo(redo: true);
    await pictures.undo();
    await pictures.settle();
    expect(pictures.drawn, isEmpty);
    expect(pictures.empty, isEmpty);
    await close(tester);
  });

  testWidgets('a PDF out of view during the undo comes back with its old picture and then gets the new one', (tester) async {
    final id = _pin(_left);
    await open(tester);
    final pictures = _Pictures(tester, const []);
    final plain = await pictures.pixels(id);
    expect(_mark(id), isTrue);
    await pictures.undo();
    await pictures.undo(redo: true);
    await pictures.settle();
    final marked = await pictures.pixels(id);
    expect(marked, isNot(plain));
    core.pan(dx: 5000, dy: 0);
    await pictures.turn();
    pictures.drawn.clear();
    await pictures.undo();
    await pictures.settle();
    expect(tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.readingOf(id), isNull);
    expect(pictures.drawn, isEmpty);
    core.pan(dx: -5000, dy: 0);
    pictures.gate = Completer();
    await tester.sendEventToBinding(TestPointer(1, PointerDeviceKind.mouse).hover(const Offset(500, 650)));
    expect(await pictures.pixels(id), marked);
    await pictures.settle();
    pictures.gate!.complete();
    await pictures.settle();
    expect(await pictures.pixels(id), plain);
    await close(tester);
  });

  testWidgets('undo of a new size or a new file draws the picture again, with the old one until then', (tester) async {
    File('test/fixtures/pdf/reading.pdf').copySync('${folder.path}/PDFs/moved.pdf');
    final id = _pin(_left);
    await open(tester);
    final pictures = _Pictures(tester, [id]);
    expect(core.resizePinnedEmbed(id: id, rect: const [40, 150, 300, 400], width: 300, commit: true), isTrue);
    await pictures.undo();
    await pictures.undo(redo: true);
    await pictures.settle();
    expect(pictures.drawn.toSet(), {id});
    expect(pictures.of(id)!.width / pictures.of(id)!.height, closeTo(300 / core.pdfEmbed(id: id)!.height, .01));
    pictures.drawn.clear();
    core.relinkPdf(id: id, original: false, link: 'moved.pdf');
    _ink();
    await pictures.undo();
    await pictures.settle();
    expect(pictures.drawn, [id]);
    expect(pictures.empty, isEmpty);
    await close(tester);
  });

  testWidgets('a PDF that cannot be shown is not tried again by an undo that leaves it alone', (tester) async {
    File('${folder.path}/PDFs/broken.pdf').writeAsStringSync('no PDF');
    final id = _pin(_left, link: 'broken.pdf');
    _ink();
    await open(tester);
    final pictures = _Pictures(tester, const []);
    expect(pictures.images.failed(~id), isTrue);
    await pictures.undo();
    expect(pictures.images.failed(~id), isTrue);
    await pictures.settle();
    expect(pictures.drawn, isEmpty);
    await close(tester);
  });

  testWidgets('a PDF in use gets its new picture when it is left, also after an export and an undo of ink', (tester) async {
    final id = _pin(_left);
    expect(core.keepPdfMarksInCanvas(id: id, stay: true), isTrue);
    await open(tester, pdfTool: PdfTool.canvas);
    final pictures = _Pictures(tester, [id]);
    final plain = await pictures.pixels(id);
    await tester.dragFrom(tester.getRect(find.byType(PdfPagesView)).center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await wait(tester);
    expect(core.pdfMarks(id: id), hasLength(1));
    final exported = pictures.images.drawPdf!(id, 64);
    await wait(tester, 5);
    expect(await tester.runAsync(() => exported), isNotNull);
    _ink();
    await pictures.undo();
    expect(core.pdfMarks(id: id), hasLength(1));
    tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs.leaveAll();
    await pictures.settle();
    expect(find.byType(PdfPagesView), findsOneWidget);
    expect(await pictures.pixels(id), isNot(plain));
    expect(pictures.empty, isEmpty);
    await close(tester);
  });

  testWidgets('deleting and restoring a foreign note refreshes a pinned picture', (tester) async {
    File('test/fixtures/pdf/thread.pdf').copySync('${folder.path}/PDFs/thread.pdf');
    final used = add(link: 'thread.pdf', pages: [(0, 1)]);
    final same = _pin(const [860, 100, 300, 300], link: 'thread.pdf', pages: [(0, 1)]);
    await open(tester);
    final pictures = _Pictures(tester, [same]);
    final before = await pictures.pixels(same);
    final reading = tester.widget<PdfPagesView>(find.descendant(of: window(used), matching: find.byType(PdfPagesView))).reading;
    final sheet = reading.spotOf(0)!;
    final note = Offset(sheet.left + sheet.width * 140 / 300, sheet.top + sheet.height * 140 / 300);
    reading.marking.erase(note, note);
    reading.marking.endErasing();
    await pictures.settle();
    expect(await pictures.pixels(same), isNot(before));
    await pictures.undo();
    await pictures.settle();
    expect(await pictures.pixels(same), before);
    await close(tester);
  });

  testWidgets('a mark in the file renews only the pictures of PDFs that hold its page', (tester) async {
    final used = add(link: 'reading.pdf', pages: const [(2, 7)]);
    final same = _pin(const [860, 100, 300, 300]);
    final other = _pin(const [860, 450, 300, 300], pages: const [(5, 2)]);
    await open(tester, pdfTool: PdfTool.canvas);
    final pictures = _Pictures(tester, [same, other]);
    final plain = await pictures.pixels(same);
    final page = tester.getRect(find.descendant(of: window(used), matching: find.byType(PdfPagesView)));
    Future<void> pen() => tester.dragFrom(page.center, const Offset(80, 40), kind: PointerDeviceKind.stylus);
    await pen();
    await wait(tester, 40);
    await pictures.settle();
    final marked = await pictures.pixels(same);
    expect(marked, isNot(plain));
    await pictures.undo();
    await pictures.settle();
    await wait(tester, 40);
    expect(await pictures.pixels(same), plain);
    expect(pictures.drawn, isNot(contains(other)));
    expect(pictures.empty, isEmpty);
    _ink();
    pictures.drawn.clear();
    await pictures.undo();
    await pictures.settle();
    expect(pictures.drawn, isEmpty);
    expect(core.pdfEmbed(id: used), isNotNull);
    await close(tester);
  });
}
