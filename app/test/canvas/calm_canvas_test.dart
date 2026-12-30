import 'dart:io';
import 'dart:typed_data' show Float32List;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/same_frame.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/canvas_feed.dart';
import 'package:canvelis/ink_layer.dart';
import 'package:canvelis/input.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_controls.dart' show DockMoreOptionsPopover, DrawingStylePopover;
import 'package:canvelis/screens/inspector.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_engine.dart';
import '../support/frames.dart';
import '../support/text_boxes.dart' as boxes;
import '../support/web_pages.dart';

const _tick = Duration(milliseconds: 16);
const _paper = Offset(700, 450);
const _barsOnly = {'tools', 'pointer', 'measured', 'awake'};

class _NoInput implements InputSink {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Card implements DirectCore {
  var _slot = 0;

  @override
  Future<core.VelloDirectTarget> open() async => core.VelloDirectTarget(id: 7, slots: 3, adapter: 'fake', deviceUuid: Uint8List(16),
      driverUuid: Uint8List(16), entry: 1, maxSide: 8192, budgetBytes: BigInt.from(256 << 20));

  @override
  Future<core.VelloDirectFrame> render(int target, int generation, List<core.VelloInkTile> changed, List<BigInt> keep,
          core.VelloPicture picture) async =>
      core.VelloDirectFrame(status: core.VelloDirectStatus.ready, slot: _slot++ % 3, generation: generation,
          width: picture.width, height: picture.height);

  @override
  core.VelloDirectStatus discard(int target, int slot, int generation) => core.VelloDirectStatus.ready;

  @override
  Future<void> close(int target) async {}
}

class _Transport implements InkTextureTransport {
  late void Function(int target, String reason) fail;

  @override
  set onFailed(void Function(int target, String reason)? callback) => fail = callback!;

  @override
  Future<List<int>> open(core.VelloDirectTarget target) async => [10, 11, 12];

  @override
  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height}) async {}

  @override
  Future<void> dropUnused(int target, int slot, int generation) async {}

  @override
  Future<void> close(int target) async {}

  @override
  Future<Map<String, Object?>> stats(int target) async => const {};
}

void main() {
  setUpAll(() => RustLib.init());

  late RunRecords records;
  late ValueNotifier<({bool shown, bool dark, String? path})> app;
  setUp(() {
    records = RunRecords(recordFrameMemory: false);
    app = ValueNotifier((shown: true, dark: false, path: null));
  });

  final (light, dark) = (CanvelisTheme.light(), CanvelisTheme.dark());

  CanvasPainter painter(WidgetTester tester) => tester.widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((paint) => paint.painter).whereType<CanvasPainter>().single;

  ui.Picture drawing(WidgetTester tester) => painter(tester).recording!;

  Set<Object?> reasonsSince(int frames) =>
      {for (final row in records.lines.where((row) => row['kind'] == 'frame').skip(frames)) ...row['reasons']! as List};

  Future<void> rest(WidgetTester tester) async {
    for (var quiet = 0; quiet < 5; quiet++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      if (tester.binding.hasScheduledFrame) quiet = 0;
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> open(WidgetTester tester, {int strokes = 12, bool paged = false,
      FlutterPresenter Function(EmbedImages images)? presenter}) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(InkLayer.channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(InkLayer.channel, null));
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    if (paged) {
      core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    } else {
      core.loadScene(seed: BigInt.zero, strokes: strokes);
    }
    core.setTool(tool: core.Tool.draw);
    await tester.pumpWidget(ValueListenableBuilder(valueListenable: app, builder: (context, now, _) => MaterialApp(
      themeAnimationDuration: Duration.zero,
      theme: now.dark ? dark : light,
      home: TickerMode(enabled: now.shown, child: CanvasScreen(
        inkLayer: false,
        records: records,
        presenter: presenter,
        canvasPath: now.path,
        settings: const DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left,
            seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
        onUpdateSettings: (next) async => next,
      )),
    )));
    await rest(tester);
  }

  Future<void> hover(WidgetTester tester, [Offset at = _paper]) =>
      tester.sendEventToBinding(TestPointer(3, PointerDeviceKind.mouse).hover(at));

  Future<void> stroke(int id, Offset from, Offset to) async {
    core.pointerDown(id: BigInt.from(id), x: from.dx, y: from.dy, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.from(id), x: to.dx, y: to.dy, tUs: BigInt.from(8000));
    core.pointerUp(id: BigInt.from(id), tUs: BigInt.from(16000));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4));
  }

  testWidgets('visible but inactive canvas resumes pictures after a hidden warning', (tester) async {
    late PictureMemory memory;
    await open(tester, presenter: (images) {
      memory = images.memory;
      return FlutterPresenter(embeds: images);
    });
    final binding = tester.binding;
    addTearDown(() => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleMemoryPressure();
    expect(memory.hidden, isTrue);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(binding.framesEnabled, isTrue);
    expect(memory.hidden, isFalse);
    await close(tester);
  });

  for (final (name, paged) in [('an endless canvas', false), ('a canvas with pages', true)]) {
    testWidgets('menus, panels and the mouse over $name use the last drawing again', (tester) async {
      await open(tester, paged: paged);
      if (paged) await stroke(1, const Offset(600, 300), const Offset(800, 500));
      boxes.addText('words', at: const Offset(650, 320), width: 120);
      await hover(tester);
      await rest(tester);
      final (before, frames) = (drawing(tester), records.totalFrames);
      final drawings = <ui.Picture>{};
      Future<void> look([int count = 4]) async {
        for (var i = 0; i < count; i++) {
          await tester.pump(_tick);
          drawings.add(drawing(tester));
        }
      }

      for (var i = 0; i < 10; i++) {
        await hover(tester, _paper + Offset(i * 9, i * 4));
        await look(1);
      }
      await tester.tap(find.byKey(const ValueKey('dock-more-options')));
      await look();
      expect(find.byType(DockMoreOptionsPopover), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await look();
      expect(find.byType(DockMoreOptionsPopover), findsNothing);
      await tester.tap(find.byTooltip('Pen'));
      await look();
      expect(find.byType(DrawingStylePopover), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await look();
      await tester.tap(find.byTooltip('More'));
      await look();
      expect(find.byType(Inspector), findsOneWidget);
      expect(records.totalFrames, greaterThan(frames + 25), reason: 'the bars are built');
      expect(_barsOnly, containsAll(reasonsSince(frames)));
      expect(drawings, {before});
      await close(tester);
    });
  }

  for (final (name, strokes) in [('ink', 12), ('no ink', 0)]) {
    Future<void> openHighlighter(WidgetTester tester) async {
      await open(tester, strokes: strokes);
      if (strokes > 0) {
        core.setTool(tool: core.Tool.highlight);
        await stroke(1, const Offset(500, 300), const Offset(900, 500));
      }
      await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump(_tick);
      await tester.tap(find.byTooltip('Highlighter'));
      await rest(tester);
      await tester.tap(find.text('Blend together'));
      await rest(tester);
    }

    testWidgets('a new highlighter setting draws a canvas with $name anew in the next frame', (tester) async {
      await openHighlighter(tester);
      final (before, frames) = (drawing(tester), records.totalFrames);
      await tester.tap(find.text('Get darker').last);
      await tester.pump();
      while (records.totalFrames == frames) {
        await tester.pump(_tick);
      }
      expect(_barsOnly, containsAll(reasonsSince(frames)));
      expect(drawing(tester), isNot(before));
      await close(tester);
    });

    testWidgets('a new path draws a canvas with $name anew in the next frame', (tester) async {
      await open(tester, strokes: strokes);
      final (before, frames) = (drawing(tester), records.totalFrames);
      app.value = (shown: true, dark: false, path: '/tmp/other.canvelis');
      await tester.pump();
      expect(_barsOnly, containsAll(reasonsSince(frames)));
      expect(drawing(tester), isNot(before));
      await close(tester);
    });
  }

  int embed() => core.listEmbeds().first.id;
  void paper(int color) {
    final now = core.canvasSpaceInfo().defaultPaper;
    core.setPaper(allPages: true, spec: core.PaperSpecOut(pattern: now.pattern, paperColor: color, basePattern: now.basePattern,
        spacingMm: now.spacingMm, marginEnabled: now.marginEnabled, marginMm: now.marginMm, lineColor: now.lineColor,
        imageAssetId: now.imageAssetId, imageCoverFit: now.imageCoverFit));
  }

  for (final (name, paged, change) in <(String, bool, void Function())>[
    ('ink', false, () => stroke(2, const Offset(500, 300), const Offset(700, 500))),
    ('undone ink', false, core.undo),
    ('a stroke under the pen', false, () {
      core.pointerDown(id: BigInt.two, x: 500, y: 300, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.two, x: 700, y: 500, tUs: BigInt.from(8000));
    }),
    ('a selection', false, () => core.selectEmbeds(ids: [embed()])),
    ('a moved text box', false, () => core.resizePinnedEmbed(id: embed(), rect: [300, 300, 200, 60], commit: true)),
    ('a renamed text box', false, () => core.renameEmbed(id: embed(), name: 'Other')),
    ('a deleted text box', false, () => core.deleteEmbed(id: embed())),
    ('a moved view', false, () => core.pan(dx: 40, dy: 0)),
    ('a closer view', false, () => core.zoomAt(x: 700, y: 450, factor: 1.2)),
    ('another paper', false, () => paper(0xFF202020)),
    ('another paper on pages', true, () => paper(0xFF202020)),
    ('a new page', true, () => core.addPage(afterActive: true)),
    ('ink on a page', true, () => stroke(2, const Offset(600, 300), const Offset(750, 500))),
    ('sent tiles thrown away', false, core.invalidateTiles),
  ]) {
    testWidgets('$name is drawn at once, though only the mouse asked for a frame', (tester) async {
      await open(tester, paged: paged);
      await stroke(1, const Offset(600, 250), const Offset(800, 260));
      boxes.addText('words', at: const Offset(650, 320), width: 120);
      await hover(tester);
      await rest(tester);
      await hover(tester);
      await tester.pump(_tick);
      await tester.pump(_tick);
      final (before, frames) = (drawing(tester), records.totalFrames);
      await tester.pump(_tick);
      expect(drawing(tester), before);
      change();
      await tester.pump(_tick);
      expect(_barsOnly, containsAll(reasonsSince(frames)));
      expect(drawing(tester), isNot(before));
      await close(tester);
    });
  }

  for (final (name, change) in <(String, void Function(WidgetTester))>[
    ('window size', (tester) => tester.view.physicalSize = const Size(1200, 800)),
    ('pixel ratio', (tester) => tester.view.devicePixelRatio = 1.5),
    ('theme', (_) => app.value = (shown: true, dark: true, path: null)),
  ]) {
    testWidgets('another $name is drawn at once', (tester) async {
      await open(tester);
      final before = drawing(tester);
      change(tester);
      await tester.pump();
      expect(drawing(tester), isNot(before));
      await close(tester);
    });
  }

  testWidgets('a canvas that is shown again is drawn at once with what changed behind it', (tester) async {
    await open(tester);
    app.value = (shown: false, dark: false, path: null);
    await rest(tester);
    final before = drawing(tester);
    await stroke(1, const Offset(600, 250), const Offset(800, 260));
    await rest(tester);
    expect(drawing(tester), before);
    app.value = (shown: true, dark: false, path: null);
    await tester.pump();
    expect(drawing(tester), isNot(before));
    await close(tester);
  });

  testWidgets('the GPU picture stays over a drawing that is used again, and its loss is drawn at once', (tester) async {
    final transport = _Transport();
    await open(tester, presenter: (images) => FlutterPresenter(
      embeds: images,
      vello: DirectVelloTiles(images.frames!, fallback: VelloTiles(images.frames!))
        ..texture = VelloTexture(frames: images.frames!, core: _Card(), transport: transport),
      onRetainedAcks: (acks) => core.acknowledgeRetainedTiles(acks: acks),
    ));
    final texture = find.byType(Texture);
    expect(texture, findsOneWidget);
    final (before, shown) = (drawing(tester), tester.widget<Texture>(texture).textureId);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    for (var i = 0; i < 10; i++) {
      await hover(tester, _paper + Offset(i * 9, 0));
      await tester.pump(_tick);
      expect(drawing(tester), before);
      expect(tester.widget<Texture>(texture).textureId, shown);
    }
    transport.fail(7, 'device lost');
    await tester.pump(_tick);
    expect(texture, findsNothing);
    expect(drawing(tester), isNot(before));
    await close(tester);
  });

  testWidgets('a text box leaves the drawing while it is typed in, and returns unchanged', (tester) async {
    await boxes.openCanvas(tester, records: records);
    boxes.addText('words');
    await hover(tester);
    await rest(tester);
    final before = drawing(tester);
    await boxes.key(tester, LogicalKeyboardKey.keyT);
    await boxes.press(tester, const Offset(220, 115));
    expect(boxes.field, findsOneWidget);
    final typing = drawing(tester);
    expect(typing, isNot(before));
    final frames = records.totalFrames;
    await tester.tap(find.byTooltip('Pen'));
    while (records.totalFrames == frames) {
      await tester.pump(_tick);
    }
    expect(boxes.field, findsNothing);
    expect(drawing(tester), isNot(typing));
    await close(tester);
  });

  testWidgets('a website that starts to play leaves the drawing', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(records: records);
    final id = await canvas.pin('a.example', const Rect.fromLTWH(400, 200, 400, 300));
    await rest(tester);
    FlutterPresenter pictures() => painter(tester).presenter as FlutterPresenter;
    final still = drawing(tester);
    await canvas.press(const Offset(600, 350));
    canvas.pages.single.loaded();
    await rest(tester);
    expect(pictures().livePages, {id});
    final live = drawing(tester);
    expect(live, isNot(still));
    await hover(tester, const Offset(100, 700));
    await tester.pump(_tick);
    await tester.pump(_tick);
    expect(drawing(tester), live, reason: 'the page plays in its own layer');
    await canvas.close();
  });

  testWidgets('crowded text is drawn until it is sharp again after a zoom', (tester) async {
    await open(tester, strokes: 0);
    for (var i = 0; i < 144; i++) {
      boxes.addText('**Box** $i\nwords', at: Offset(150.0 + i % 12 * 90, 60.0 + i ~/ 12 * 60), width: 80);
    }
    await hover(tester);
    await rest(tester);
    FlutterPresenter pictures() => painter(tester).presenter as FlutterPresenter;
    core.zoomAt(x: 700, y: 450, factor: 1.1);
    await hover(tester);
    await tester.pump(_tick);
    expect(pictures().texts.sharp, isFalse);
    for (var i = 0; i < 12; i++) {
      await tester.pump(_tick);
    }
    expect(pictures().texts.sharp, isTrue);
    final sharp = drawing(tester);
    await tester.pump(_tick);
    expect(drawing(tester), sharp);
    await close(tester);
  });

  group('stylus clock recorder ownership', () {
    const size = Size(800, 600);
    CanvasFeed makeFeed({VoidCallback? onStart}) {
      final pictures = FlutterPresenter();
      addTearDown(pictures.dispose);
      return CanvasFeed(
        memory: PictureMemory(), frames: Frames(), controller: CanvasController(FakeEngine()),
        input: CanvasInput(_NoInput()), records: records, ink: InkLayer((_) {}), presenter: pictures,
        frameOf: (_, _, _) => infiniteFrame([]), onStrokeStart: onStart ?? () {},
      )..viewport = size;
    }

    void send(CanvasFeed feed, PointerEvent event, InputKind kind) =>
        feed.enqueue(event, kind, 100, refreshHz: 60, prediction: false, hand: false);

    Future<void> cutoff(WidgetTester tester, CanvasFeed feed, double x) async {
      tester.binding.scheduleFrameCallback((_) {
        final taken = feed.takeInput(size, refreshRate: 60, pixelRatio: 1);
        final frame = core.FrameOut(
          floatingEmbeds: const [], pinnedEmbeds: const [], tiles: const [], activeMesh: emptyMesh(),
          activeTip: core.ScreenPoint(x: x, y: 0), spaceKind: core.SpaceKind.infinite,
          pages: const [], activePageIndex: 0, pageCount: 0,
        );
        feed.record(frame, taken, reasons: {FrameReason.pointer}, refreshHz: 60, prediction: false);
      });
      await tester.pump();
    }

    setUp(() {
      records = RunRecords(recordFrameMemory: false, webHandoff: (complete) => complete(1000));
    });

    const down = PointerDownEvent(pointer: 42, kind: PointerDeviceKind.stylus, position: Offset(10, 0));
    const other = PointerDownEvent(pointer: 77, kind: PointerDeviceKind.stylus, position: Offset(50, 0));
    const up = PointerUpEvent(pointer: 42, kind: PointerDeviceKind.stylus, position: Offset(10, 0));

    for (final consumed in [false, true]) {
      for (final action in ['interrupt', 'pinch', 'pen']) {
        testWidgets('touch preemption $action consumed=$consumed', (tester) async {
          var starts = 0;
          final feed = makeFeed(onStart: () => starts++);
          final peer = makeFeed();
          addTearDown(feed.dispose);
          addTearDown(peer.dispose);
          send(peer, other, InputKind.down);
          await cutoff(tester, peer, 51);
          send(feed, const PointerDownEvent(pointer: 77, kind: PointerDeviceKind.touch, position: Offset(20, 0)), InputKind.down);
          if (consumed) await cutoff(tester, feed, 22);
          if (action == 'pinch') {
            send(feed, const PointerDownEvent(pointer: 42, kind: PointerDeviceKind.touch, position: Offset(10, 0)), InputKind.down);
          } else {
            send(feed, down, InputKind.down);
            if (action == 'interrupt') {
              send(feed, const PointerMoveEvent(pointer: 42, kind: PointerDeviceKind.stylus,
                  position: Offset(30, 0)), InputKind.move);
              feed.interruptHold(42, finish: true);
            }
          }
          await cutoff(tester, feed, 14);
          await tester.pump(const Duration(milliseconds: 160));
          final quiet = feed.quiet.value;
          await cutoff(tester, feed, 15);
          final later = records.lines.last;
          final live = records.retainedCounts['live_pointers'];
          await cutoff(tester, peer, 53);
          final peerLag = records.lines.last['tip_lag_px'];
          feed.cancel();
          peer.cancel();
          expect(starts, action == 'pinch' ? 1 : 2);
          expect(quiet, action == 'pen');
          expect(later['first_use'], isNull);
          expect(later['tip_lag_px'], action == 'pen' ? 5 : null);
          expect(live, action == 'interrupt' ? 1 : 2);
          expect(peerLag, 3);
          expect(records.retainedCounts['live_pointers'], 0);
        });
      }
    }

    testWidgets('direct cancel clears recorded first use only for its feed', (tester) async {
      final feed = makeFeed(), peer = makeFeed();
      addTearDown(feed.dispose);
      addTearDown(peer.dispose);
      for (final current in [feed, peer]) {
        send(current, down, InputKind.down);
        await cutoff(tester, current, 12);
        expect(records.lines.last['first_use'], 'first_stroke');
      }
      feed.cancel();
      await cutoff(tester, feed, 24);
      final later = records.lines.last;
      await cutoff(tester, peer, 15);
      final peerFrame = records.lines.last;
      peer.cancel();
      expect(later['first_use'], isNull);
      expect(later['tip_lag_px'], isNull);
      expect(peerFrame['first_use'], 'first_stroke');
      expect(peerFrame['tip_lag_px'], 5);
      expect(records.retainedCounts['live_pointers'], 0);
    });

    for (final next in ['none', 'lift', 'cancel', 'competitor']) {
      testWidgets('first cutoff finishes interrupted ink before $next', (tester) async {
        var starts = 0;
        final feed = makeFeed(onStart: () => starts++);
        final peer = makeFeed();
        addTearDown(feed.dispose);
        addTearDown(peer.dispose);
        send(peer, down, InputKind.down);
        await cutoff(tester, peer, 12);
        send(feed, down, InputKind.down);
        send(feed, const PointerMoveEvent(pointer: 42, kind: PointerDeviceKind.stylus,
            position: Offset(30, 0)), InputKind.move);
        feed.interruptHold(42, finish: true);
        if (next == 'lift') send(feed, up, InputKind.up);
        if (next == 'cancel') {
          send(feed, const PointerCancelEvent(pointer: 42, kind: PointerDeviceKind.stylus), InputKind.cancel);
        }
        if (next == 'competitor') send(feed, other, InputKind.down);
        await cutoff(tester, feed, 54);
        final joined = records.lines.last;
        final rows = records.lines.where((row) =>
            row['kind'] == 'input' && row['frame_id'] == joined['frame_id']).toList();
        expect(rows.map((row) => row['phase']), [
          'down', 'move', if (next == 'lift') 'up', if (next == 'cancel') 'cancel', if (next == 'competitor') 'down',
        ]);
        expect(rows.map((row) => row['input_id']).toSet(), hasLength(rows.length));
        expect(joined['samples'], rows.length);
        expect(joined['first_use'], 'first_stroke');
        await tester.pump(const Duration(milliseconds: 160));
        final quiet = feed.quiet.value;
        await cutoff(tester, feed, 55);
        final later = records.lines.last;
        await cutoff(tester, peer, 15);
        final peerLag = records.lines.last['tip_lag_px'];
        feed.cancel();
        peer.cancel();
        expect(starts, next == 'competitor' ? 2 : 1);
        expect(quiet, next == 'competitor');
        expect(later['first_use'], isNull);
        expect(joined['tip_lag_px'], next == 'competitor' ? 4 : null);
        expect(later['tip_lag_px'], next == 'competitor' ? 5 : null);
        expect(peerLag, 5);
        expect(records.retainedCounts['pending_inputs'], 0);
        expect(records.retainedCounts['live_pointers'], 0);
      });
    }

    testWidgets('pending peer with the same pointer survives cancellation', (tester) async {
      final first = makeFeed(), peer = makeFeed();
      addTearDown(first.dispose);
      addTearDown(peer.dispose);
      send(first, down, InputKind.down);
      send(peer, down, InputKind.down);
      first.cancel();
      await cutoff(tester, peer, 13);
      final inputs = records.lines.where((row) => row['kind'] == 'input').toList();
      expect(inputs.map((row) => row['input_id']).toSet(), hasLength(2));
      expect(inputs.first['gesture'], 'ignored');
      expect(inputs.first['frame_id'], isNull);
      expect(inputs.last['gesture'], 'draw');
      expect(inputs.last['frame_id'], records.lines.last['frame_id']);
      expect(records.lines.last['tip_lag_px'], 3);
      expect(records.retainedCounts['live_pointers'], 1);
      peer.cancel();
    });

    testWidgets('disposing one live feed leaves peer tip history intact', (tester) async {
      final first = makeFeed(), peer = makeFeed();
      addTearDown(peer.dispose);
      send(peer, down, InputKind.down);
      await cutoff(tester, peer, 11);
      send(first, const PointerDownEvent(pointer: 42, kind: PointerDeviceKind.stylus,
          position: Offset(90, 0)), InputKind.down);
      await cutoff(tester, first, 92);
      expect(records.lines.last['tip_lag_px'], 2);
      first.dispose();
      await cutoff(tester, peer, 15);
      expect(records.lines.last['tip_lag_px'], 5);
      send(peer, up, InputKind.up);
      await cutoff(tester, peer, 15);
      expect(records.retainedCounts['live_pointers'], 0);
    });

    for (final dispose in [false, true]) {
      testWidgets('ignored consumed pen is retired dispose=$dispose', (tester) async {
        final feed = makeFeed();
        send(feed, down, InputKind.down);
        send(feed, other, InputKind.down);
        await cutoff(tester, feed, 12);
        expect(records.lines[1]['gesture'], 'ignored');
        expect(records.lines[1]['frame_id'], isA<int>());
        if (dispose) {
          feed.dispose();
        } else {
          feed.cancel();
          addTearDown(feed.dispose);
        }
        expect(records.retainedCounts['live_pointers'], 0);
        expect(records.retainedCounts['pending_inputs'], 0);
      });
    }

    for (final keep in [false, true]) {
      testWidgets('empty drain forgets only the finished feed keepPenContact=$keep', (tester) async {
        final feed = makeFeed(), peer = makeFeed();
        addTearDown(feed.dispose);
        addTearDown(peer.dispose);
        send(feed, down, InputKind.down);
        await cutoff(tester, feed, 12);
        expect(records.lines.last['tip_lag_px'], 2);
        send(peer, down, InputKind.down);
        await cutoff(tester, peer, 13);
        expect(records.retainedCounts['pending_inputs'], 0);
        expect(records.retainedCounts['live_pointers'], 2);
        final rows = records.lines.length;
        feed.drain(keepPenContact: keep);
        expect(records.lines, hasLength(rows));
        expect(feed.input.drawing, isFalse);
        await cutoff(tester, feed, 24);
        expect(records.lines.last['tip_lag_px'], isNull);
        expect(records.lines.last['first_use'], isNull);
        expect(records.retainedCounts['live_pointers'], 1);
        await cutoff(tester, peer, 15);
        expect(records.lines.last['tip_lag_px'], 5);
        send(peer, up, InputKind.up);
        await cutoff(tester, peer, 15);
        expect(records.retainedCounts['live_pointers'], 0);
      });
    }

    for (final drain in [false, true]) {
      testWidgets('queued up cannot attribute a later tip to stale ink drain=$drain', (tester) async {
        final feed = makeFeed();
        addTearDown(feed.dispose);
        send(feed, down, InputKind.down);
        await cutoff(tester, feed, 12);
        expect(records.lines.last['tip_lag_px'], 2);
        send(feed, up, InputKind.up);
        if (drain) {
          feed.drain();
          feed.endQuiet();
        } else {
          feed.cancel();
        }
        expect(records.lines.last['frame_id'], isNull);
        expect(records.lines.last['gesture'], drain ? 'draw' : 'ignored');
        await cutoff(tester, feed, 24);
        expect(records.lines.last['tip_lag_px'], isNull);
        expect(records.retainedCounts['live_pointers'], 0);
      });
    }
  });

  for (final terminal in ['cancel', 'dispose', 'drain']) {
    test('stylus clock interrupted input terminates without a frame on $terminal', () {
      final pictures = FlutterPresenter();
      final feed = CanvasFeed(
        memory: PictureMemory(), frames: Frames(), controller: CanvasController(FakeEngine()),
        input: CanvasInput(_NoInput()), records: records, ink: InkLayer((_) {}), presenter: pictures,
        frameOf: (_, _, _) => throw UnimplementedError(), onStrokeStart: () {},
      );
      addTearDown(pictures.dispose);
      void send(PointerEvent event, InputKind kind) => feed.enqueue(event, kind, 100,
          refreshHz: 60, prediction: false, hand: false);
      send(const PointerDownEvent(pointer: 42, kind: PointerDeviceKind.stylus), InputKind.down);
      send(const PointerMoveEvent(pointer: 42, kind: PointerDeviceKind.stylus), InputKind.move);
      feed.interruptHold(42);
      if (terminal == 'drain') feed.drain();
      if (terminal == 'cancel') feed.cancel();
      if (terminal != 'cancel') feed.dispose();
      expect(records.retainedCounts['pending_inputs'], 0);
      expect(records.retainedCounts['live_pointers'], 0);
      expect(records.lines, hasLength(2));
      expect(records.lines.map((row) => row['gesture']), everyElement('ignored'));
      expect(records.lines.map((row) => row['frame_id']), everyElement(isNull));
      if (terminal == 'cancel') feed.dispose();
      send(const PointerUpEvent(pointer: 42, kind: PointerDeviceKind.stylus), InputKind.up);
      expect(records.lines, hasLength(2));
    });
  }

  test('a failed rough retry leaves the last recorded layers together', () {
    final pictures = FlutterPresenter();
    final feed = CanvasFeed(
      memory: PictureMemory(),
      frames: Frames(),
      controller: CanvasController(FakeEngine()),
      input: CanvasInput(_NoInput()),
      records: records,
      ink: InkLayer((_) {}),
      presenter: pictures,
      frameOf: (_, _, _) => throw UnimplementedError(),
      onStrokeStart: () {},
    );
    addTearDown(feed.dispose);
    addTearDown(pictures.dispose);
    void show(core.FrameOut frame) => feed.present(frame, const Size(375, 667),
        reasons: {FrameReason.texture}, assets: const {}, deskColor: Colors.white);
    final good = infiniteFrame([]);
    show(good);
    final recording = feed.recording;
    pictures.screenUpload.releaseHeld();
    final failed = infiniteFrame([], selection: core.SelectionOut(
      bounds: Float32List(4), outline: Float32List(0), pivot: Float32List(2), moved: Float32List(2),
      hasInk: true, hasEmbed: false, angle: 0, scale: 1,
    ));
    show(failed);
    expect(feed.recording, same(recording));
    expect(feed.visibleFrame, same(good));
    show(good);
    expect(feed.recording, isNot(same(recording)));
  });

  test('a drawing is used again only while all that the app puts in it is the same', () async {
    core.loadScene(seed: BigInt.zero, strokes: 3);
    final first = await createTestImage(width: 2, height: 2);
    final second = await createTestImage(width: 3, height: 3);
    final pictures = FlutterPresenter();
    final feed = CanvasFeed(
      memory: PictureMemory(),
      frames: Frames(),
      controller: CanvasController(FakeEngine()),
      input: CanvasInput(_NoInput()),
      records: records,
      ink: InkLayer((_) {}),
      presenter: pictures,
      frameOf: (_, _, _) => throw UnimplementedError(),
      onStrokeStart: () {},
    );
    const size = Size(800, 600);
    final engine = RustEngine();
    core.FrameOut frame() => engine.frame(size.width, size.height, 0);
    ui.Picture? present({FrameReason reason = FrameReason.tools, Size size = size, Color desk = const Color(0xFFEEEEEE), ui.Image? image}) {
      feed.present(frame(), size, reasons: {reason}, assets: {1: image ?? first}, deskColor: desk);
      return feed.recording;
    }

    void settle() {
      present();
      expect(present(), present());
    }

    for (final (name, change) in <(String, void Function())>[
      ('reason', () => present(reason: FrameReason.texture)),
      ('window', () => present(size: const Size(700, 600))),
      ('desk', () => present(desk: const Color(0xFF111111))),
      ('paper image', () => present(image: second)),
      ('pixel ratio', () => feed.pixelRatio = 2),
      ('typed text', () => pictures.texts.typed = 4),
      ('page size', () => pictures.pageWidthMm = 100),
      ('live page', () => pictures.livePages = {7}),
      ('frame taken without a drawing', () => feed.ingest(frame())),
      ('lost drawing', feed.invalidatePresentation),
    ]) {
      settle();
      final before = feed.recording;
      change();
      if (feed.recording == before) present();
      expect(feed.recording, isNot(before), reason: name);
    }
    feed.dispose();
    pictures.dispose();
    first.dispose();
    second.dispose();
  });

  test('live fills prevent drawing reuse on both infinite and paged canvases', () {
    final fill = outlineRun(0x40808080);
    for (final paged in [false, true]) {
      core.FrameOut frame(bool active) => core.FrameOut(
        pinnedEmbeds: const [],
        floatingEmbeds: const [],
        tiles: const [],
        activeMesh: emptyMesh(),
        activeFill: !paged && active ? fill : null,
        spaceKind: paged ? core.SpaceKind.pages : core.SpaceKind.infinite,
        pages: [
          if (paged) core.PageFrameOut(
            pinnedEmbeds: const [],
            pageId: BigInt.one,
            pageNumber: 1,
            rectScreen: Float32List.fromList([0, 0, 100, 100]),
            paper: lightPaper,
            tiles: const [],
            activeMesh: emptyMesh(),
            activeFill: active ? fill : null,
            hasOverflow: false,
          ),
        ],
        activePageIndex: 0,
        pageCount: paged ? 1 : 0,
      );
      expect(sameFrame(frame(false), frame(false)), isTrue);
      expect(sameFrame(frame(false), frame(true)), isFalse);
      expect(sameFrame(frame(true), frame(false)), isFalse);
      expect(sameFrame(frame(true), frame(true)), isFalse);
    }
  });

  test('every field of a frame is compared before a drawing is used again', () {
    final compared = File('lib/canvas/render/same_frame.dart').readAsStringSync();
    for (final (file, types) in [
      ('api', ['FrameOut', 'PageFrameOut', 'SelectionOut', 'EmbedFrame', 'FloatingEmbedOut']),
      ('scene', ['VisibleTile']),
    ]) {
      final source = File('lib/src/rust/$file.dart').readAsStringSync();
      for (final type in types) {
        final start = source.indexOf('class $type {');
        final fields = RegExp(r'^  final .* (\w+);$', multiLine: true)
            .allMatches(source.substring(start, source.indexOf('const $type(', start)));
        expect(fields, isNotEmpty);
        final body = RegExp('\\($type\\??  *last, .*?;\\n', dotAll: true).firstMatch(compared)![0]!;
        for (final field in fields) {
          expect(body, contains('next.${field[1]}'), reason: '$type.${field[1]}');
        }
      }
    }
  });
}
