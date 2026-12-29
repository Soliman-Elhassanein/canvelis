import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/zoom_route.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderStack;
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

  const viewport = Size(1440, 900);

  void checkViewport(WidgetTester tester) {
    final native = ui.PlatformDispatcher.instance.view(id: tester.view.viewId)!;
    expect(tester.view.physicalSize, native.physicalSize);
    expect(tester.view.devicePixelRatio, native.devicePixelRatio);
    debugPrint('PERF native=${native.physicalSize.width}x${native.physicalSize.height} dpr=${native.devicePixelRatio} '
        'logical=${viewport.width}x${viewport.height}');
    expect(tester.getRect(find.byType(CanvelisApp)), Offset.zero & viewport);
  }

  Future<Map<String, dynamic>> watchFrames(WidgetTester tester, String key,
      Future<void> Function(void Function(int, String) mark) run) async {
    final switcher = tester.element(find.byType(ZoomSwitcher));
    final frames = <int, ({int cycle, String action, String screen})>{};
    final timings = <ui.FrameTiming>[];
    var phase = (0, 'before');
    var watching = true;
    void sample(Duration _) {
      if (!watching) return;
      final number = tester.platformDispatcher.frameData.frameNumber;
      if (number >= 0 && switcher.mounted) {
        final zoom = switcher.widget as ZoomSwitcher;
        final stack = switcher.findRenderObject();
        final screen = stack is RenderStack && stack.childCount > 1
            ? 'overlay'
            : zoom.zooms(zoom.child) ? 'canvas' : 'desk';
        frames[number] = (cycle: phase.$1, action: phase.$2, screen: screen);
      }
      binding.addPostFrameCallback(sample);
    }

    binding.addPostFrameCallback(sample);
    binding.addTimingsCallback(timings.addAll);
    try {
      await binding.watchPerformance(() async {
        await run((cycle, action) => phase = (cycle, action));
        phase = (0, 'after');
      }, reportKey: key);
    } finally {
      watching = false;
      binding.removeTimingsCallback(timings.addAll);
    }
    final summary = binding.reportData![key] as Map<String, dynamic>;
    final measured = timings.sublist(timings.length - (summary['frame_count'] as int));
    int build(ui.FrameTiming t) => t.buildDuration.inMicroseconds;
    int raster(ui.FrameTiming t) => t.rasterDuration.inMicroseconds;
    int total(ui.FrameTiming t) => build(t) + raster(t);
    expect(measured.map(build), orderedEquals(summary['frame_build_times'] as List<int>));
    expect(measured.map(raster), orderedEquals(summary['frame_rasterizer_times'] as List<int>));
    final groups = <String, List<ui.FrameTiming>>{'all': measured};
    for (final t in measured) {
      final f = frames[t.frameNumber];
      final group = f == null ? 'unmatched' : '${f.action}/${f.cycle == 1 ? 'first' : 'later'}/${f.screen}';
      (groups[group] ??= []).add(t);
    }
    for (final MapEntry(key: label, value: group) in groups.entries) {
      ui.FrameTiming peak(int Function(ui.FrameTiming) cost) => group.reduce((a, b) => cost(a) >= cost(b) ? a : b);
      String describe(ui.FrameTiming t) {
        final f = frames[t.frameNumber];
        return 'frame=${t.frameNumber} cycle=${f?.cycle} action=${f?.action} screen=${f?.screen} '
            'buildUs=${build(t)} rasterUs=${raster(t)} sumUs=${total(t)}';
      }
      final b = peak(build), r = peak(raster), both = peak(total);
      debugPrint('PERF $key group=$label count=${group.length} sameFrame=${total(both) == build(b) + raster(r)} '
          'peakBuild(${describe(b)}) peakRaster(${describe(r)}) peakSum(${describe(both)})');
    }
    return summary;
  }

  Future<void> desk(WidgetTester tester, int canvases, {Stopwatch? watch}) async {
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
    await tester.pumpWidget(OverflowBox(
      alignment: Alignment.topLeft,
      minWidth: viewport.width,
      maxWidth: viewport.width,
      minHeight: viewport.height,
      maxHeight: viewport.height,
      child: Builder(builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(size: viewport),
        child: CanvelisApp(
          initialSettings: settings,
          settingsStore: store,
          previewCache: previews,
          trashStore: TrashStore(),
          journalDirectory: '${root.path}/journal',
          inkLayer: false,
        ),
      )),
    ));
  }

  testWidgets('zoom-open and zoom-close keep frames under budget', (tester) async {
    await desk(tester, 1);
    await _until(tester, find.text('Canvas 0000'));
    await _frames(tester, 30);
    checkViewport(tester);
    final summary = await watchFrames(tester, 'zoom_switch', (mark) async {
      for (var i = 0; i < 20; i++) {
        mark(i + 1, 'open');
        await tester.tap(find.text('Canvas 0000').last);
        await _frames(tester, 24);
        mark(i + 1, 'close');
        await tester.tap(find.byTooltip('Back'));
        await _frames(tester, 24);
      }
    });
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
    checkViewport(tester);
    binding.reportData ??= {};
    binding.reportData!['desk_1000_open_ms'] = watch.elapsedMilliseconds;
    debugPrint('PERF desk_1000_open_ms=${watch.elapsedMilliseconds}');
    expect(watch.elapsedMilliseconds, lessThan(1000), reason: 'Desk with 1,000 canvases opens in < 1 s');
    final summary = await watchFrames(tester, 'desk_scroll', (mark) async {
      for (var i = 0; i < 6; i++) {
        mark(i + 1, 'scroll');
        await tester.fling(find.byKey(const ValueKey('desk')), const Offset(0, -900), 2500);
        await _frames(tester, 40);
      }
    });
    final average = (summary['average_frame_build_time_millis'] as num) + (summary['average_frame_rasterizer_time_millis'] as num);
    debugPrint('PERF desk_scroll average=$average worst=${(summary['worst_frame_build_time_millis'] as num) + (summary['worst_frame_rasterizer_time_millis'] as num)}');
    expect(average, lessThanOrEqualTo(16.7), reason: 'Desk scrolls at 60 fps on average');
  });
}
