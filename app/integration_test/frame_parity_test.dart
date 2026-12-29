import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/export/export_runner.dart' show screenPng;
import 'package:canvelis/screens/image_import.dart' show decodeUiImage;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pictures.dart' show inkLine;
import '../test/support/pump.dart';
import 'vello_benchmark_metrics.dart' show isSoftwareAdapter;
import 'vello_parity.dart';

const _paper = core.PaperSpecOut(
  pattern: core.PaperPattern.blank,
  paperColor: 0xfffdfbf5,
  basePattern: core.PaperPattern.blank,
  spacingMm: 5,
  marginEnabled: false,
  marginMm: 25,
  lineColor: 0xff8090a0,
  imageCoverFit: true,
);

void _selectRed() {
  core.setTool(tool: core.Tool.select);
  final id = BigInt.from(2000);
  core.pointerDown(id: id, x: 130, y: 365, tUs: BigInt.from(2000000));
  core.pointerUp(id: id, tUs: BigInt.from(2010000));
  expect(core.selectionCount(), 1);
}

enum _Scene { blue, separate, moved }

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('cold pen, selection placement and screen PNG preserve opaque paper and ink order', (tester) async {
    final policy = RendererPolicy.fromEnvironment();
    final fallback = Platform.environment['CANVELIS_EXPECT_FALLBACK'] == '1' ||
        const String.fromEnvironment('CANVELIS_EXPECT_FALLBACK') == '1';
    if (fallback) expect(policy.directMode, DirectMode.on);
    final useDirect = policy.directMode != DirectMode.off && !fallback;
    final mismatches = <String>[];
    for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
      expect(core.setPaper(spec: _paper, allPages: true), isNull);
      await tester.pumpWidget(appAt(size));
      final pictures = canvasPainter(tester).presenter as FlutterPresenter;
      final tiles = pictures.vello!;
      final direct = tiles is DirectVelloTiles ? tiles : null;
      final texture = direct?.texture;
      final cache = direct?.fallback ?? tiles;
      expect(direct != null, policy.directMode != DirectMode.off);
      bool readbackReady() => cache.ready > 0 && !cache.moving && cache.debugPending == 0;

      Future<void> inspect(String step, _Scene scene, {bool selected = false}) async {
        final frame = canvasPainter(tester).frame;
        final route = pictures.lastInkPath;
        final label = '${size.width} $step ${route.name}';
        expect(route, isNot(InkPresentationPath.unknown), reason: label);
        if (selected) expect(frame.selection?.hasInk, isTrue, reason: label);
        final trace = useDirect && scene != _Scene.blue;
        if (trace) {
          debugPrint('frame parity $label moved=${frame.selection?.moved} held=${texture!.holdsScreen} '
              'main=${texture.covering} coversFloating=${texture.coversFloating} '
              'showsFloating=${texture.showsFloating} floatingExact=${texture.floatingExact}');
        }

        void check(ByteData bytes, double ratio, {required bool png}) {
          const paper = 0xfdfbf5ff, blue = 0x1565c0ff, red = 0xc62828ff;
          final width = (size.width * ratio).ceil();
          final source = png ? 'PNG' : 'screen';
          final samples = <String>[];
          void at(int x, int y, int rgba) {
            final offset = ((y * ratio).floor() * width + (x * ratio).floor()) * 4;
            final actual = bytes.getUint32(offset);
            final hex = actual.toRadixString(16);
            samples.add('($x,$y)=$hex');
            if (actual != rgba) {
              mismatches.add('$label $source ($x,$y) expected RGBA ${rgba.toRadixString(16)}, got $hex');
            }
          }

          at(95, 475, blue);
          at(95, 450, scene == _Scene.moved ? red : blue);
          at(170, 450, scene == _Scene.moved ? red : paper);
          at(170, 475, paper);
          at(170, 365, scene == _Scene.separate ? red : paper);
          final underHandle = scene == _Scene.moved ? red : paper;
          at(142, 450, selected && !png ? 0xffffffff : underHandle);
          if (scene != _Scene.blue) debugPrint('frame parity $label $source RGBA ${samples.join(' ')}');
        }

        check(await screenPixels(tester.view.devicePixelRatio), tester.view.devicePixelRatio, png: false);
        if (trace) {
          debugPrint('frame parity $label after capture main=${await texture!.platformStats()} '
              'floating=${await texture.floatingStats()}');
        }
        final image = (await decodeUiImage(await screenPng(pictures, frame, size)))!;
        try {
          final expected = ((size.width * 2).round(), (size.height * 2).round());
          if ((image.width, image.height) != expected) {
            mismatches.add('$label PNG expected $expected, got ${(image.width, image.height)}');
          } else {
            check((await image.toByteData())!, 2, png: true);
          }
        } finally {
          image.dispose();
        }
        debugPrint('frame parity $label');
      }

      Future<void> repaint() async {
        coreChanged(tester);
        await tester.pump();
      }

      Future<void> checkFrames(String step, _Scene scene, {bool selected = false}) async {
        await repaint();
        if (selected) expect(canvasPainter(tester).frame.selection!.moved, [0, 85]);
        await inspect('$step first', scene, selected: selected);
        await pumpUntil(
          tester,
          () => useDirect
              ? direct!.usedInLastPaint && (selected ? texture!.floatingExact : texture!.exactCovering)
              : readbackReady() && (!fallback || texture!.failure != null),
          waitingFor: '$step settled at $size',
        );
        await repaint();
        if (useDirect) {
          expect(texture!.opened, isTrue);
          expect(texture.adapter!.trim(), isNotEmpty);
          expect(isSoftwareAdapter(texture.adapter), isFalse);
          expect((await texture.platformStats())['presented'], greaterThan(0));
          expect(pictures.lastInkPath, InkPresentationPath.gpuDirect);
        } else if (policy.readbackPreferGpu) {
          expect(tiles.gpuTiles, greaterThan(0));
          expect(pictures.lastInkPath, selected ? InkPresentationPath.mixed : InkPresentationPath.gpuReadback);
        } else {
          expect(tiles.gpuTiles, 0);
          expect(pictures.lastInkPath, InkPresentationPath.cpuReadback);
          if (fallback) {
            expect(texture!.targetId, isNull);
            expect(direct!.usedInLastPaint, isFalse);
            if (Platform.isLinux) expect(texture.failure, contains('no Vulkan adapter'));
          }
        }
        await inspect('$step settled', scene, selected: selected);
      }

      try {
        core.setTool(tool: core.Tool.draw);
        core.setPenKind(ballpoint: true, dashed: false);
        core.setPenStyle(color: 0xff1565c0, widthPx: 16);
        final pen = BigInt.from(1000);
        core.pointerDown(id: pen, x: 95, y: 410, tUs: BigInt.zero);
        for (var i = 1; i <= 10; i++) {
          core.pointerMove(id: pen, x: 95, y: 410 + 9.0 * i, tUs: BigInt.from(1000 * i));
        }
        await repaint();
        expect(canvasPainter(tester).frame.activeTransform, isNotNull);
        expect(pictures.lastInkPath, InkPresentationPath.cpuReadback);
        await inspect('cold pen down', _Scene.blue);
        await repaint();
        await pumpUntil(tester, readbackReady, waitingFor: 'held pen raster at $size');
        await repaint();
        expect(pictures.lastInkPath,
            policy.readbackPreferGpu ? InkPresentationPath.gpuReadback : InkPresentationPath.cpuReadback);
        await inspect('held pen settled', _Scene.blue);
        core.pointerUp(id: pen, tUs: BigInt.from(11000));
        await checkFrames('released pen', _Scene.blue);

        core.setPenStyle(color: 0xffc62828, widthPx: 16);
        inkLine(35, 365, 225, 365);
        await checkFrames('second pen', _Scene.separate);
        _selectRed();
        final drag = BigInt.from(3000);
        core.pointerDown(id: drag, x: 130, y: 365, tUs: BigInt.from(3000000));
        core.pointerMove(id: drag, x: 130, y: 450, tUs: BigInt.from(3010000));
        await checkFrames('dragged over blue', _Scene.moved, selected: true);
        core.pointerUp(id: drag, tUs: BigInt.from(3020000));
        core.clearSelection();
        await checkFrames('dropped over blue', _Scene.moved);
      } finally {
        await texture?.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    }
    if (mismatches.isNotEmpty) fail(mismatches.join('\n'));
  });
}
