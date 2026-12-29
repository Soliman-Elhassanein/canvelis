import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_benchmark_metrics.dart' show isSoftwareAdapter;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('platform direct texture smoke: genuine GPU direct or honest safe fallback', (tester) async {
    final mode = RendererPolicy.fromEnvironment().directMode;
    if (mode == DirectMode.off) return;

    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(const SpikeApp());
    await tester.pump();

    final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
    expect(target, findsOneWidget);
    final painter = tester.widget<CustomPaint>(target).painter! as CanvasPainter;
    final pictures = painter.presenter as FlutterPresenter;
    final direct = pictures.vello! as DirectVelloTiles;

    for (var n = 0; n < 16; n++) {
      final id = BigInt.from(n + 1);
      core.pointerDown(id: id, x: 80, y: 200 + n * 4.0, tUs: BigInt.from(n * 10000));
      core.pointerMove(id: id, x: 220, y: 200 + n * 4.0, tUs: BigInt.from(n * 10000 + 4000));
      core.pointerUp(id: id, tUs: BigInt.from(n * 10000 + 8000));
    }

    coreChanged(tester);
    for (var i = 0; i < 60 && !direct.usedInLastPaint && direct.texture?.failure == null; i++) {
      await tester.pump(const Duration(milliseconds: 25));
    }

    final texture = direct.texture!;
    if (texture.opened && direct.usedInLastPaint) {
      final adapter = texture.adapter;
      expect(adapter, isNotNull);
      expect(adapter!.trim(), isNotEmpty);
      expect(isSoftwareAdapter(adapter), isFalse, reason: 'direct adapter: $adapter');
      final path = direct.activePath;
      expect(path, anyOf(VelloPresentationPath.gpuDirect, VelloPresentationPath.mixed));
      for (var step = 0; step < 4; step++) {
        core.pan(dx: 6, dy: -3);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 25));
      }
      final stats = await texture.platformStats();
      expect(stats['failure'], anyOf(null, ''));
      expect(stats['presented'], greaterThan(0));
      expect(stats['activeTargets'], 1);
      debugPrint('vello platform smoke: adapter=$adapter, path=${path.name}, stats=$stats');
    } else {
      expect(mode, isNot(DirectMode.force), reason: 'force mode must not silently fall back: ${texture.failure}');
      expect(direct.activePath, isNot(VelloPresentationPath.gpuDirect),
          reason: 'fallback must never be labeled gpuDirect');
      core.pan(dx: 6, dy: -3);
      coreChanged(tester);
      for (var i = 0; i < 120 &&
          (pictures.lastInkPath != InkPresentationPath.cpuReadback || direct.ready == 0); i++) {
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(direct.ready, greaterThan(0), reason: 'Vello CPU fallback rasterizes the synthetic strokes');
      expect(direct.gpuTiles, 0, reason: 'automatic fallback uses software Vello');
      expect(pictures.lastInkPath, InkPresentationPath.cpuReadback);
      expect(texture.failure, isNotNull, reason: 'a slow direct start is not a capability refusal');
      expect(texture.targetId, isNull);
      expect(direct.usedInLastPaint, isFalse);
      debugPrint('vello platform smoke: degraded safely path=${direct.activePath.name}, failure=${texture.failure}');
    }

    await tester.pumpWidget(const SizedBox.shrink());
    await texture.flushCloses();
    expect(texture.targetId, isNull);
    if (texture.adapter != null) expect((await texture.globalStats())['activeTargets'], 0);
  });
}
