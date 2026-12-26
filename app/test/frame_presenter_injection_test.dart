import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/frame_presenter.dart';
import 'package:canvelis/embeds/floating_layer.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/ink_layer.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Noting implements FramePresenter {
  _Noting(this.images);

  final EmbedImages images;
  final updates = <core.FrameOut>[];
  final paints = <({core.FrameOut frame, bool chrome, double? pixelRatio})>[];
  final viewports = <ui.Size>[];
  final overlaps = <HighlighterOverlap>[];
  var disposals = 0;

  void _alive() {
    if (disposals > 0) throw StateError('a disposed presenter was given a frame');
  }

  @override
  set viewport(ui.Size size) => viewports.add(size);

  @override
  set overlap(HighlighterOverlap overlap) => overlaps.add(overlap);

  @override
  void update(core.FrameOut frame) {
    _alive();
    updates.add(frame);
  }

  @override
  void paint(ui.Canvas canvas, core.FrameOut frame, {bool selectionChrome = true, double? pixelRatio}) {
    _alive();
    paints.add((frame: frame, chrome: selectionChrome, pixelRatio: pixelRatio));
  }

  @override
  void dispose() => disposals++;
}

final _noMesh = Mesh(vertices: Float32List(0), indices: Uint32List(0),
  outlinePoints: Float32List(0), outlineCounts: Uint32List(0));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('a presenter borrows an image cache and leaves it to its owner', () async {
    final disposals = <ui.Image, int>{};
    ui.Image.onDispose = (image) => disposals[image] = (disposals[image] ?? 0) + 1;
    addTearDown(() => ui.Image.onDispose = null);
    final png = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
    final images = EmbedImages((_) => png);
    Future<ui.Image> decoded() async {
      while (images.lookup(1, 12, 1) == null) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      return images.lookup(1, 12, 1)!;
    }
    final kept = await decoded();

    Future<Uint8List> paintImage(FlutterPresenter presenter) async {
      final frame = core.FrameOut(floatingEmbeds: const [], tiles: const [], activeMesh: _noMesh,
        pinnedEmbeds: [core.EmbedFrame(id: 1, assetId: 1, name: '', rect: Float64List.fromList([0, 0, 8, 8]),
          kind: core.EmbedKind.image, textStamp: 0, pageWidth: 340, damaged: false, selected: false, fullLength: false, seeThrough: false)],
        spaceKind: core.SpaceKind.infinite, pages: const [], activePageIndex: 0, pageCount: 0);
      presenter.viewport = const Size(8, 8);
      presenter.update(frame);
      final recorder = ui.PictureRecorder();
      presenter.paint(ui.Canvas(recorder), frame);
      final picture = recorder.endRecording();
      final shot = await picture.toImage(8, 8);
      final bytes = (await shot.toByteData())!.buffer.asUint8List();
      shot.dispose();
      picture.dispose();
      return bytes;
    }

    for (var i = 0; i < 2; i++) {
      final presenter = FlutterPresenter(embeds: images);
      expect((await paintImage(presenter))[(4 * 8 + 4) * 4 + 3], 255, reason: 'presenter $i draws the shared image');
      presenter.dispose();
      expect(images.lookup(1, 12, 1), same(kept), reason: 'disposing presenter $i keeps the shared image');
      expect(disposals[kept], isNull);
    }

    images.dispose();
    expect(disposals[kept], 1, reason: 'the owner releases the shared image once');
    images.dispose();
    expect(disposals[kept], 1);
  });

  testWidgets('the canvas screen puts frames on screen and disposes through any FramePresenter', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, (_) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, null));
    core.loadScene(seed: BigInt.zero, strokes: 3);
    _Noting? made;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(inkLayer: false, presenter: (images) => made = _Noting(images)),
    ));
    await tester.pump();

    final presenter = made!;
    expect(presenter, isNot(isA<FlutterPresenter>()));
    expect(presenter.overlaps, isNotEmpty, reason: 'the highlighter setting reaches the presenter');
    expect(presenter.updates, isNotEmpty, reason: 'frames reach the injected presenter');
    expect(presenter.viewports.last, const Size(800, 600));
    final painter = tester.widget<CustomPaint>(find.byWidgetPredicate(
        (widget) => widget is CustomPaint && widget.painter is CanvasPainter)).painter! as CanvasPainter;
    expect(painter.presenter, same(presenter));
    expect(presenter.paints.map((paint) => paint.frame), contains(same(painter.frame)),
        reason: 'the screen recording of the shown frame is painted by the injected presenter');
    expect(presenter.updates.last, same(painter.frame));
    expect(tester.widget<FloatingLayer>(find.byType(FloatingLayer)).images, same(presenter.images),
        reason: 'the presenter draws pinned images from the images the screen panels use');

    final png = await tester.runAsync(() => screenPng(presenter, painter.frame, const Size(8, 8)));
    expect(png, isNotEmpty);
    expect(presenter.paints.last.chrome, isFalse, reason: 'the screen export paints without chrome');

    final paints = presenter.paints.length;
    await tester.pumpWidget(const SizedBox.shrink());
    expect(presenter.disposals, 1);
    expect(presenter.paints.length, paints, reason: 'nothing is painted after dispose');
  });
}
