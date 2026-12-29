import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/floating_layer.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

final _requireGpu = Platform.environment['CANVELIS_REQUIRE_GPU'] != null;
const _area = Size(480, 360);
const _ratio = 2.0;

Future<Uint8List> _png(int width, int height, void Function(ui.Canvas) draw) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return png;
}

FloatingEmbedOut _window(int id, int asset, Rect rect,
        {FloatingState state = FloatingState.open, bool damaged = false}) =>
    FloatingEmbedOut(id: id, assetId: asset, name: 'Image $id', textStamp: 0,
        rect: Float64List.fromList([rect.left, rect.top, rect.width, rect.height]), state: state, kind: EmbedKind.image, pageWidth: 340, damaged: damaged);

({int inside, double edges}) _compare(Uint8List vello, Uint8List flutter, int width) {
  final height = flutter.length ~/ 4 ~/ width;
  int at(Uint8List image, int x, int y, int c) => image[(y * width + x) * 4 + c];
  var inside = 0, edges = 0;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      var diff = 0;
      for (var c = 0; c < 4; c++) {
        diff = math.max(diff, (at(flutter, x, y, c) - at(vello, x, y, c)).abs());
      }
      if (diff <= 3) continue;
      var edge = false;
      for (var dy = -1; dy <= 1 && !edge; dy++) {
        for (var dx = -1; dx <= 1 && !edge; dx++) {
          final (nx, ny) = (x + dx, y + dy);
          if (nx < 0 || ny < 0 || nx >= width || ny >= height) continue;
          for (var c = 0; c < 4; c++) {
            if ((at(flutter, nx, ny, c) - at(flutter, x, y, c)).abs() > 8) edge = true;
          }
        }
      }
      if (edge) {
        edges++;
      } else {
        inside++;
      }
    }
  }
  return (inside: inside, edges: edges / (width * height));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final assets = <int, Uint8List>{};
  setUpAll(() async {
    await RustLib.init();
    assets[1] = await _png(8, 8, (c) {
      c.drawRect(const Rect.fromLTWH(0, 0, 4, 4), Paint()..color = const Color(0xFFE53935));
      c.drawRect(const Rect.fromLTWH(4, 0, 4, 4), Paint()..color = const Color(0xFF1E88E5));
      c.drawRect(const Rect.fromLTWH(0, 4, 4, 4), Paint()..color = const Color(0xFF43A047));
      c.drawRect(const Rect.fromLTWH(4, 4, 4, 4), Paint()..color = const Color(0x80FDD835));
    });
    assets[2] = await _png(16, 4, (c) {
      c.drawRect(const Rect.fromLTWH(0, 0, 8, 4), Paint()..color = const Color(0xFF6D4C41));
      c.drawRect(const Rect.fromLTWH(8, 0, 8, 4), Paint()..color = const Color(0xFF00ACC1));
    });
    assets[3] = Uint8List.fromList([1, 2, 3, 4]);
    assets[4] = await _png(256, 256, (c) {
      for (var x = 0; x < 256; x += 16) {
        c.drawRect(Rect.fromLTWH(x.toDouble(), 0, 8, 256), Paint()..color = const Color(0xFF1E88E5));
      }
    });
    assets[5] = await _png(128, 128, (c) {
      c.drawRect(const Rect.fromLTWH(0, 0, 64, 128), Paint()..color = const Color(0xFFE53935));
      c.drawRect(const Rect.fromLTWH(64, 0, 64, 128), Paint()..color = const Color(0xFF1E88E5));
    });
  });

  for (final gpu in [false, true]) {
    testWidgets('floating pictures show Vello views ${gpu ? 'from the GPU' : 'from the CPU'} that match Flutter',
        (tester) async {
      tester.view.devicePixelRatio = _ratio;
      tester.view.physicalSize = _area * _ratio;
      addTearDown(tester.view.reset);
      final images = EmbedImages((id) => assets[id]);
      addTearDown(images.dispose);
      var ready = 0;
      final composer = VelloComposer(Frames(() => ready++), preferGpu: gpu);
      addTearDown(composer.dispose);
      final boundary = GlobalKey();
      var windows = [_window(1, 1, const Rect.fromLTWH(40, 60, 160, 120))];

      Widget build({required bool vello}) => MaterialApp(
            home: RepaintBoundary(
              key: boundary,
              child: ColoredBox(
                color: const Color(0xFFF4F1EA),
                child: FloatingLayer(
                  embeds: windows,
                  area: Offset.zero & _area,
                  phone: false,
                  images: images,
                  pixelRatio: _ratio,
                  actionsFor: null,
                  focused: null,
                  accepts: (_) => true,
                  onMove: (_, _, _, _) {},
                  onActions: (_) {},
                  onFocus: (_) {},
                  onPin: (_, _) {},
                  onClone: (_) {},
                  onLayer: (_, _) {},
                  onMinimize: (_) {},
                  onCopy: (_, {required cut}) {},
                  titleOf: (_, name) => EmbedTitle(name: name, onRename: (_) {}),
                  controls: (child, _) => child,
                  webWindow: (_, _, _) => const SizedBox(),
                  pdfWindow: (_, _) => const SizedBox(),
                  composer: vello ? composer : null,
                ),
              ),
            ),
          );

      Future<Uint8List> screen() async {
        final render = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await tester.runAsync(() async {
          final image = await render.toImage(pixelRatio: _ratio);
          final bytes = (await image.toByteData())!.buffer.asUint8List();
          image.dispose();
          return bytes;
        });
        return image!;
      }

      Future<void> settle(String step) async {
        for (var i = 0; i < 4000; i++) {
          final before = composer.windowFrames;
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pumpWidget(build(vello: true));
          if (composer.windowFrames - before == windows.length && !composer.pending) return;
        }
        fail('$step: no Vello view arrived');
      }

      Future<void> matches(String step, {required int views}) async {
        final before = composer.windowFrames;
        await tester.pumpWidget(build(vello: true));
        expect(composer.windowFrames - before, views, reason: '$step: pictures Vello drew');
        final vello = await screen();
        await tester.pumpWidget(build(vello: false));
        final flutter = await screen();
        final result = _compare(vello, flutter, (_area.width * _ratio).round());
        expect(result.inside, 0, reason: '$step: pixels away from edges that differ from Flutter');
        expect(result.edges, lessThan(0.01), reason: '$step: share of edge pixels that differ');
        await tester.pumpWidget(build(vello: true));
      }

      await tester.pumpWidget(build(vello: true));
      expect(composer.windowFrames, 0, reason: 'the first paint is Flutter while the image decodes');
      await settle('first view');
      await matches('first view', views: 1);
      expect(composer.bytes - composer.heldBytes, lessThanOrEqualTo(160 * 120 * _ratio * _ratio * 4),
          reason: 'the magnified view fits its physical display area');
      if (_requireGpu && gpu) expect(composer.windowGpuFrames, greaterThan(0), reason: 'the GPU drew it');
      if (!gpu) expect(composer.windowGpuFrames, 0);

      var jobs = composer.jobs;
      windows = [_window(1, 1, const Rect.fromLTWH(75.5, 80.25, 160, 120))];
      await matches('moved', views: 1);
      expect(composer.jobs, jobs, reason: 'a move draws the view it holds, with no new render');

      windows = [_window(1, 1, const Rect.fromLTWH(75.5, 80.25, 220, 150))];
      await tester.pumpWidget(build(vello: true));
      final resized = composer.windowFrames;
      await settle('resized');
      expect(composer.jobs, greaterThan(jobs), reason: 'a new size renders a new view');
      expect(resized, greaterThan(0));
      await matches('resized', views: 1);

      windows = [...windows, _window(2, 2, const Rect.fromLTWH(180, 140, 192, 48))];
      await tester.pumpWidget(build(vello: true));
      await settle('a second, overlapping picture');
      await matches('overlapping, the second on top', views: 2);
      jobs = composer.jobs;
      windows = windows.reversed.toList();
      await matches('overlapping, the first on top', views: 2);
      expect(composer.jobs, jobs, reason: 'a new order renders nothing');
      expect(composer.windows, 2);

      windows = [for (final w in windows) w.id == 1 ? _window(1, 1, floatingRectOf(w), state: FloatingState.minimized) : w];
      await tester.pumpWidget(build(vello: true));
      expect(composer.windows, 1, reason: 'a minimized picture lets go of its view');
      await matches('one minimized', views: 1);
      windows = [for (final w in windows) w.id == 1 ? _window(1, 1, floatingRectOf(w)) : w];
      await tester.pumpWidget(build(vello: true));
      await settle('restored');
      await matches('restored', views: 2);
      windows = [for (final w in windows) w.id == 2 ? _window(2, 2, floatingRectOf(w), state: FloatingState.closed) : w];
      await tester.pumpWidget(build(vello: true));
      expect(composer.windows, 1, reason: 'a closed picture lets go of its view');
      await matches('one closed', views: 1);

      windows = [_window(1, 2, floatingRectOf(windows.first))];
      await tester.pumpWidget(build(vello: true));
      await settle('replaced');
      await matches('replaced content', views: 1);

      final drawn = composer.windowFrames;
      windows = [_window(1, 2, floatingRectOf(windows.first), damaged: true)];
      await matches('damaged, with its text', views: 0);
      windows = [_window(1, 3, floatingRectOf(windows.first))];
      await tester.pumpWidget(build(vello: true));
      for (var i = 0; i < 4000 && !images.failed(3); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pumpWidget(build(vello: true));
      }
      expect(images.failed(3), isTrue);
      await matches('content that cannot decode, with its text', views: 0);
      expect(composer.windowFrames, drawn, reason: 'Flutter draws the placeholder');
      expect(ready, greaterThan(0));

      windows = [_window(1, 4, const Rect.fromLTWH(75.25, 80.25, 112.5, 112.5))];
      await tester.pumpWidget(build(vello: true));
      await settle('downscaled at half a physical pixel');
      await matches('downscaled at half a physical pixel', views: 1);

      windows = [_window(1, 5, const Rect.fromLTWH(75.25, 80.25, 128, 128))];
      await tester.pumpWidget(build(vello: true));
      await settle('double size at half a physical pixel');
      await matches('double size at half a physical pixel', views: 1);
      expect(composer.bytes - composer.heldBytes, lessThanOrEqualTo(256 * 256 * 4),
          reason: 'a double-size picture fits its physical display area');

      await tester.pumpWidget(const SizedBox.shrink());
      expect(composer.windows, 0, reason: 'a closed layer lets go of every view');
    });
  }
}
