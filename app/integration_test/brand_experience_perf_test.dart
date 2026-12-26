import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class _DeskPreviews extends PreviewCache {
  _DeskPreviews({required super.cacheDirectory});

  final pending = <Future<PreviewResult>>{};

  @override
  Future<PreviewResult> getPreview(String canvasPath, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    String? title,
  }) {
    final preview = super.getPreview(canvasPath, overlap: overlap, title: title);
    pending.add(preview);
    return preview.whenComplete(() => pending.remove(preview));
  }
}

Future<void> _frames(WidgetTester tester, int count) async {
  for (var i = 0; i < count; i++) {
    await tester.pump();
    await Future<void>.delayed(const Duration(milliseconds: 16));
  }
}

Future<void> _until(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
    await _frames(tester, 1);
  }
  expect(finder, findsWidgets);
}

Future<List<int>> _canvasBytes() async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
  core.pointerDown(id: BigInt.one, x: 180, y: 240, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: 600, y: 520, tUs: BigInt.from(1000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
  return core.saveDocument(canvasId: LocalStore.newCanvasId());
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  setUpAll(() async => RustLib.init());

  Future<void> desk(WidgetTester tester, int canvases, {Stopwatch? watch}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    final root = await Directory.systemTemp.createTemp('canvelis-perf-');
    final previews = _DeskPreviews(cacheDirectory: '${root.path}/cache');
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await Future.wait(previews.pending);
      await root.delete(recursive: true);
    });
    final folder = Directory('${root.path}/Canvases')..createSync();
    final bytes = await _canvasBytes();
    for (var i = 0; i < canvases; i++) {
      File('${folder.path}/Canvas ${i.toString().padLeft(4, '0')}.cnvl').writeAsBytesSync(bytes);
    }
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true,
      seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});
    final store = SettingsStore(directory: '${root.path}/settings');
    await store.save(settings);
    watch?.start();
    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: previews,
      trashStore: TrashStore(),
      journalDirectory: '${root.path}/journal',
      inkLayer: false,
    ));
  }

  testWidgets('zoom-open and zoom-close keep frames under budget', (tester) async {
    await desk(tester, 1);
    await _until(tester, find.text('Canvas 0000'));
    await _frames(tester, 30);
    await binding.watchPerformance(() async {
      for (var i = 0; i < 20; i++) {
        await tester.tap(find.text('Canvas 0000').last);
        await _frames(tester, 24);
        await tester.tap(find.byTooltip('Back'));
        await _frames(tester, 24);
      }
    }, reportKey: 'zoom_switch');
    final summary = binding.reportData!['zoom_switch'] as Map<String, dynamic>;
    final worst = (summary['worst_frame_build_time_millis'] as num) + (summary['worst_frame_rasterizer_time_millis'] as num);
    final average = (summary['average_frame_build_time_millis'] as num) + (summary['average_frame_rasterizer_time_millis'] as num);
    binding.reportData!['zoom_switch_checks'] = {'worst_build_plus_raster_ms': worst, 'average_build_plus_raster_ms': average};
    debugPrint('PERF zoom_switch worst=$worst average=$average');
    expect(worst, lessThanOrEqualTo(32), reason: 'no frame over 32 ms');
    expect(average, lessThanOrEqualTo(16.7), reason: 'typical frame within 16.7 ms');
  });

  testWidgets('the Desk with 1,000 canvases opens in under a second and scrolls smoothly', (tester) async {
    final watch = Stopwatch();
    await desk(tester, 1000, watch: watch);
    await _until(tester, find.byKey(const ValueKey('desk')));
    await _until(tester, find.byWidgetPredicate((w) => w.key is ValueKey<String> &&
        (w.key! as ValueKey<String>).value.startsWith('desk-sheet-')));
    watch.stop();
    binding.reportData ??= {};
    binding.reportData!['desk_1000_open_ms'] = watch.elapsedMilliseconds;
    debugPrint('PERF desk_1000_open_ms=${watch.elapsedMilliseconds}');
    expect(watch.elapsedMilliseconds, lessThan(1000), reason: 'Desk with 1,000 canvases opens in < 1 s');
    await binding.watchPerformance(() async {
      for (var i = 0; i < 6; i++) {
        await tester.fling(find.byKey(const ValueKey('desk')), const Offset(0, -900), 2500);
        await _frames(tester, 40);
      }
    }, reportKey: 'desk_scroll');
    final summary = binding.reportData!['desk_scroll'] as Map<String, dynamic>;
    final average = (summary['average_frame_build_time_millis'] as num) + (summary['average_frame_rasterizer_time_millis'] as num);
    debugPrint('PERF desk_scroll average=$average worst=${(summary['worst_frame_build_time_millis'] as num) + (summary['worst_frame_rasterizer_time_millis'] as num)}');
    expect(average, lessThanOrEqualTo(16.7), reason: 'Desk scrolls at 60 fps on average');
  });
}
