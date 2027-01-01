import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/render/flutter_presenter.dart' show CanvasPainter, FlutterPresenter;
import 'package:canvelis/canvas/render/ink_replay.dart' show InkReplay, replayCount;
import 'package:canvelis/embeds/recorder_box.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart' show loadExternalLibrary;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' show ExternalLibraryLoaderConfig;
import 'package:flutter_test/flutter_test.dart';

import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';

Future<void> settleAudio(WidgetTester tester, core.AudioMode mode) async {
  for (var i = 0; i < 60; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 40));
    if (core.audioState().mode == mode) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await frames(tester);
      return;
    }
  }
  expect(core.audioState().mode, mode);
}

bool skipCapture({bool linuxOnly = true}) {
  if (linuxOnly && !Platform.isLinux) {
    markTestSkipped('Requires Linux');
    return true;
  }
  if (core.silentAudio()) return false;
  markTestSkipped('Requires the silent-audio test library');
  return true;
}

const _audioTimeout = Duration(seconds: 5);

Future<void> interruptRecorder(WidgetTester tester) async {
  const codec = StandardMethodCodec();
  var replied = false;
  unawaited(tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'canvelis/recorder', codec.encodeMethodCall(const MethodCall('stop')), (reply) {
      codec.decodeEnvelope(reply!);
      replied = true;
    },
  ));
  await pumpUntil(tester, () => replied, waitingFor: 'recorder interruption acknowledgement');
  expect(core.audioState().mode, core.AudioMode.idle);
}

Future<void> checkSeekPixels(WidgetTester tester, int id, BigInt key, core.ReplayStroke stroke) async {
  final boundary = GlobalKey();
  Future<List<int>> paint(InkReplay replay, BigInt sample) async {
    final view = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.from(16667), replay: (id, key));
    final layer = replay.layer(view, view, sample, const Color(0xffdb4000), HighlighterOverlap.blend,
        (group, prefix) => core.replayLayerPaths(group: group, prefix: prefix));
    await tester.pumpWidget(Center(child: RepaintBoundary(key: boundary, child: SizedBox(width: 400, height: 240,
      child: Stack(alignment: Alignment.topLeft, children: [?layer])))));
    final image = (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
    final bytes = await tester.runAsync(() => image.toByteData());
    image.dispose();
    return bytes!.buffer.asUint8List();
  }

  expect(stroke.count, greaterThan(8));
  final samples = [
    for (final part in [1, 3, 7, 8, 2, 6, 0, 5]) stroke.start + (stroke.end - stroke.start) * BigInt.from(part) ~/ BigInt.from(8),
    stroke.end + BigInt.from(16800),
    stroke.start - BigInt.one,
  ];
  final warm = InkReplay();
  final frames = [for (final at in samples) await paint(warm, at)];
  expect(frames[0], isNot(equals(frames[2])));
  await tester.pumpWidget(const SizedBox.shrink());
  warm.dispose();
  for (final (i, at) in samples.indexed) {
    core.clearReplay();
    final fresh = InkReplay();
    expect(await paint(fresh, at), frames[i], reason: 'sample $at');
    await tester.pumpWidget(const SizedBox.shrink());
    fresh.dispose();
  }
}

void _expectTakeClosed(String path) {
  expect(core.audioState().mode, core.AudioMode.idle);
  expect(core.audioState().error, isNull);
  final target = File(path).resolveSymbolicLinksSync();
  for (final entry in Directory('/proc/self/fd').listSync(followLinks: false).whereType<Link>()) {
    try {
      expect(entry.targetSync(), isNot(target));
    } on PathNotFoundException {
      continue;
    }
  }
  debugPrint('Recorder idle, take closed, rssBytes=${ProcessInfo.currentRss}');
}

class _RecorderDrift {
  _RecorderDrift(this.initial);

  static const rate = 48000;
  final BigInt initial;
  double peakMs = 0;
  Duration peakAt = Duration.zero;

  double checkpoint(Duration elapsed, BigInt samples) {
    final recorded = (samples - initial).toInt() * Duration.microsecondsPerSecond;
    final expected = elapsed.inMicroseconds * rate;
    final errorMs = (recorded - expected).abs() / (rate * Duration.microsecondsPerMillisecond);
    if (errorMs > peakMs) {
      peakMs = errorMs;
      peakAt = elapsed;
    }
    return errorMs;
  }

  bool accepts(Duration target) => target < const Duration(hours: 1) || peakMs <= 50;
}

Future<void> _recorderSoak(WidgetTester tester, Duration duration, int count) async {
  expect(Platform.isLinux, isTrue);
  expect(const bool.fromEnvironment('RECORDER_TEST'), isTrue);
  expect(core.silentAudio(), isTrue);
  final folder = Directory.systemTemp.createTempSync('recorder-soak-');
  addTearDown(() => folder.deleteSync(recursive: true));
  addTearDown(() => core.stopAudio().timeout(_audioTimeout));
  const microphone = MethodChannel('canvelis/microphone');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(microphone, (call) async => call.method == 'request');
  addTearDown(() => messenger.setMockMethodCallHandler(microphone, null));
  final settings = DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true);
  await openCanvas(tester, settings: settings);
  final id = core.addRecorder()!;
  coreChanged(tester);
  await frames(tester);
  final canvasId = List.filled(16, 7);
  final saves = <(int, List<int>)>[];
  final windows = <(BigInt, BigInt)>[];
  const color = 0xff234500;
  const rate = _RecorderDrift.rate;
  Future<void> snapshot() async {
    final timer = Stopwatch()..start();
    final bytes = await tester.runAsync(() => core.saveDocument(canvasId: canvasId).timeout(_audioTimeout));
    saves.add((windows.length, bytes!));
    debugPrint('Recorder strokes=${windows.length} saveUs=${timer.elapsedMicroseconds} rssBytes=${ProcessInfo.currentRss}');
  }

  final clock = Stopwatch();
  var maxReadUs = 0;
  (BigInt, Duration) readClock() {
    final start = clock.elapsedMicroseconds;
    final state = core.audioState();
    final readUs = clock.elapsedMicroseconds - start;
    if (readUs > maxReadUs) maxReadUs = readUs;
    expect(state.error, isNull);
    expect(state.mode, core.AudioMode.recording);
    expect(state.id, id);
    return (state.samples, Duration(microseconds: start + readUs ~/ 2));
  }

  debugPrint('Recorder targetSeconds=${duration.inSeconds} rssBytes=${ProcessInfo.currentRss}');
  await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
  await pumpUntilFound(tester, find.byKey(ValueKey('recorder-stop-$id')));
  clock.start();
  final (initial, baseline) = readClock();
  final drift = _RecorderDrift(initial);
  BigInt recordingSamples() {
    final (samples, at) = readClock();
    drift.checkpoint(at - baseline, samples);
    return samples;
  }

  Future<void> waitUntil(Duration deadline) async {
    final remaining = baseline + deadline - clock.elapsed;
    if (remaining > Duration.zero) {
      await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: remaining.inMilliseconds + 1)));
    }
  }

  for (var i = 0; i < count; i++) {
    await waitUntil(duration * i ~/ count);
    final pointer = BigInt.from(i + 1);
    final y = 150.0 + i * .5;
    core.setPenStyle(color: color + i, widthPx: 2);
    final before = recordingSamples();
    if (i > 0) expect(before, greaterThan(windows.last.$2));
    core.pointerDown(id: pointer, x: 200, y: y, tUs: BigInt.from(clock.elapsedMicroseconds));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    final during = recordingSamples();
    expect(during, greaterThan(before));
    core.pointerMove(id: pointer, x: 300, y: y + 10, tUs: BigInt.from(clock.elapsedMicroseconds));
    core.pointerUp(id: pointer, tUs: BigInt.from(clock.elapsedMicroseconds));
    windows.add((before, during));
    if ((i + 1) % (count ~/ 4) == 0) await snapshot();
  }
  await waitUntil(duration);
  final (last, end) = readClock();
  clock.stop();
  final elapsed = end - baseline;
  final errorMs = drift.checkpoint(elapsed, last);
  final observed = (last - initial).toInt() / rate;
  debugPrint('Silent recorder expectedSeconds=${elapsed.inMicroseconds / Duration.microsecondsPerSecond} '
      'observedSeconds=$observed samples=$initial..$last absoluteErrorMs=$errorMs '
      'peakErrorMs=${drift.peakMs} peakAtUs=${drift.peakAt.inMicroseconds} '
      'maxReadUs=$maxReadUs backendSampleAge=unknown');
  await interruptRecorder(tester);
  final (name, length) = core.recorderSound(id: id)!;
  final path = '${folder.path}/Sounds/$name';
  _expectTakeClosed(path);
  expect(elapsed, greaterThanOrEqualTo(duration));
  expect(drift.accepts(duration), isTrue, reason: 'Silent recorder peak ${drift.peakMs} ms exceeds 50 ms at ${drift.peakAt}');
  expect(length, greaterThanOrEqualTo(last));
  expect(await tester.runAsync(() => core.soundSamples(path: path).timeout(_audioTimeout)), length);
  await tester.pumpWidget(const SizedBox.shrink());
  await snapshot();
  final key = BigInt.parse(name.split(' ').last.split('.').first, radix: 16);
  final timings = <(BigInt, BigInt)>[];
  for (final (size, bytes) in saves) {
    core.newCanvas();
    expect(await tester.runAsync(() => core.openDocument(bytes: bytes).timeout(_audioTimeout)), canvasId);
    expect(core.recorderSound(id: id)!.$1, name);
    expect(core.debugSessionStats().strokeCount, BigInt.from(size));
    final frame = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.from(16667), replay: (id, key));
    final strokes = [for (final group in frame.replay!) ...core.replayLayerPaths(group: group.index)];
    expect(strokes, hasLength(size));
    for (final (i, stroke) in strokes.indexed) {
      expect(stroke.color, color + i);
      expect(stroke.points, isNotEmpty);
      expect(stroke.start, greaterThanOrEqualTo(windows[i].$1));
      expect(stroke.start, lessThanOrEqualTo(windows[i].$2));
      expect(stroke.end, greaterThanOrEqualTo(windows[i].$2));
      expect(stroke.end, greaterThan(stroke.start));
      expect(stroke.end, lessThanOrEqualTo(i + 1 < count ? windows[i + 1].$1 : last));
      if (i == timings.length) timings.add((stroke.start, stroke.end));
      expect((stroke.start, stroke.end), timings[i]);
    }
  }
  expect(core.recorderSound(id: id), (name, length));
  core.clearReplay();
  await openCanvas(tester, blank: false, settings: settings);
  final play = find.byKey(ValueKey('recorder-play-$id'));
  final pause = find.byKey(ValueKey('recorder-pause-$id'));
  RecorderBox box() => tester.widget<RecorderBox>(find.byKey(ValueKey('recorder-$id')));
  final middle = length ~/ BigInt.two;
  final tail = length - BigInt.from(rate);
  for (final at in [BigInt.zero, middle, tail]) {
    if (core.audioState().mode == core.AudioMode.idle) {
      await tester.tap(play);
      await pumpUntilFound(tester, pause);
      await pumpUntil(tester, () => core.audioState().samples > BigInt.zero);
    }
    await tester.tap(pause);
    await pumpUntil(tester, () => box().mode == core.AudioMode.paused);
    box().onSeek(at);
    await pumpUntil(tester, () => box().samples == at && core.audioState().samples == at);
    expect(core.audioState().mode, core.AudioMode.paused);
    await tester.tap(play);
    await pumpUntil(tester, () => core.audioState().mode == core.AudioMode.playing && core.audioState().samples > at);
    expect(core.audioState().samples, lessThan(at + BigInt.from(rate)));
    expect(core.audioState().error, isNull);
    await pumpUntilFound(tester, pause);
    if (at == middle) {
      await interruptRecorder(tester);
      await pumpUntilGone(tester, find.byKey(const ValueKey('ink-replay')));
      _expectTakeClosed(path);
    }
  }
  await pumpUntil(tester, () => core.audioState().mode == core.AudioMode.idle);
  expect(core.audioState().samples, length);
  expect(core.recorderSound(id: id), (name, length));
  await tester.pumpWidget(const SizedBox.shrink());
  core.newCanvas();
  _expectTakeClosed(path);
}

void main() {
  setUpAll(() async {
    const recorderTest = bool.fromEnvironment('RECORDER_TEST');
    const library = ExternalLibraryLoaderConfig(stem: 'canvelis_core', ioDirectory: 'rust/target/recorder/release/', webPrefix: null);
    await RustLib.init(externalLibrary: recorderTest ? await loadExternalLibrary(library) : null);
    if (recorderTest) expect(core.silentAudio(), isTrue);
    await loadTextFonts();
    await (FontLoader('InstrumentSerif')..addFont(rootBundle.load('assets/fonts/InstrumentSerif-Regular.ttf'))).load();
  });

  test('silent recorder drift accepts exactly 50 ms in either direction and rejects one more sample', () {
    const hour = Duration(hours: 1);
    final initial = BigInt.from(12345);
    final expected = initial + BigInt.from(172800000);
    for (final sign in [-1, 1]) {
      final drift = _RecorderDrift(initial);
      expect(drift.checkpoint(hour, expected), 0);
      expect(drift.checkpoint(hour, expected + BigInt.from(sign * 2399)), lessThan(50));
      expect(drift.checkpoint(hour, expected + BigInt.from(sign * 2400)), 50);
      expect(drift.accepts(hour), isTrue);
      expect(drift.checkpoint(hour, expected + BigInt.from(sign * 2401)), greaterThan(50));
      expect(drift.accepts(hour), isFalse);
    }
  });

  test('silent recorder drift uses active elapsed time and retains a peak after recovery', () {
    final drift = _RecorderDrift(BigInt.zero);
    const early = Duration(seconds: 12, microseconds: 1);
    expect(drift.checkpoint(early, BigInt.from(573600)), 50.001);
    expect(drift.accepts(const Duration(seconds: 12)), isTrue);
    const end = Duration(hours: 1, milliseconds: 125);
    expect(drift.checkpoint(end, BigInt.from(172806000)), 0);
    expect(drift.peakMs, 50.001);
    expect(drift.peakAt, early);
    expect(drift.accepts(const Duration(hours: 1)), isFalse);
  });

  const soak = String.fromEnvironment('RECORDER_SOAK');
  if (soak.isNotEmpty) {
    final (duration, count) = switch (soak) {
      'quick' => (const Duration(seconds: 12), 12),
      'hour' => (const Duration(hours: 1), 360),
      _ => throw ArgumentError.value(soak, 'RECORDER_SOAK'),
    };
    testWidgets('silent recorder soak', (tester) => _recorderSoak(tester, duration, count),
        timeout: Timeout(duration + const Duration(minutes: 2)));
  }

  testWidgets('minimize keeps a recorder pinned and the Embeds eye and row restore it', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    final name = core.listEmbeds().single.name;
    final box = find.byKey(ValueKey('pinned-recorder-$id'));
    final before = tester.getRect(box);
    await pillAction(tester, id, 'Minimize to Embeds');
    await frames(tester);
    expect(box, findsNothing);
    expect(core.listEmbeds().single.floating, isFalse);
    await tester.tap(find.byTooltip('Embeds'));
    await frames(tester);
    final show = find.byTooltip('Show $name');
    final hide = find.byTooltip('Hide $name');
    expect(find.descendant(of: show, matching: find.byIcon(Icons.visibility_off_outlined)), findsOneWidget);
    await tester.tap(show);
    await frames(tester);
    expect(tester.getRect(box), before);
    expect(find.descendant(of: hide, matching: find.byIcon(Icons.visibility_outlined)), findsOneWidget);
    await tester.tap(hide);
    await frames(tester);
    expect(box, findsNothing);
    await tester.tap(find.byTooltip('Go to $name'));
    await frames(tester);
    expect(box, findsOneWidget);
    expect(core.listEmbeds().single.id, id);
    expect(core.listEmbeds().single.state, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('minimizing during permission keeps Stop reachable and saves the recording', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(_audioTimeout));
    final messenger = tester.binding.defaultBinaryMessenger;
    const microphone = MethodChannel('canvelis/microphone');
    final pending = Completer<bool>();
    messenger.setMockMethodCallHandler(microphone, (_) => pending.future);
    addTearDown(() => messenger.setMockMethodCallHandler(microphone, null));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.asking);
    await pillAction(tester, id, 'Minimize to Embeds');
    pending.complete(true);
    final stop = find.byKey(const ValueKey('recorder-stop-away'));
    await pumpUntilFound(tester, stop.hitTestable());
    expect(find.byKey(ValueKey('pinned-recorder-$id')), findsNothing);
    await pumpUntil(tester, () => core.audioState().samples > BigInt.zero);
    await tester.tap(stop);
    await settleAudio(tester, core.AudioMode.idle);
    final (name, samples) = core.recorderSound(id: id)!;
    expect(samples, greaterThan(BigInt.zero));
    expect(await tester.runAsync(() => core.soundSamples(path: '${folder.path}/Sounds/$name').timeout(_audioTimeout)), samples);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final hand in [false, true]) {
    testWidgets('pen drag from recorder button stays off canvas, hand $hand', (tester) async {
      await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
      final id = core.addRecorder()!;
      coreChanged(tester);
      await frames(tester);
      if (hand) await tapDockTool(tester, 'Hand');
      await frames(tester);
      final box = find.byKey(ValueKey('recorder-$id'));
      final before = tester.getCenter(box);
      await tester.drag(find.byKey(ValueKey('recorder-import-$id')), const Offset(-140, 0), kind: PointerDeviceKind.stylus);
      await frames(tester);
      expect(tester.getCenter(box), before);
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
    });
  }

  testWidgets('a trackpad pan over a recorder button moves the canvas and presses nothing', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    final box = find.byKey(ValueKey('recorder-$id'));
    for (final button in ['record', 'import']) {
      for (final by in const [Offset(-40, 0), Offset(0, -40)]) {
        final before = tester.getCenter(box);
        final at = tester.getCenter(find.byKey(ValueKey('recorder-$button-$id')));
        final pad = TestPointer(7, PointerDeviceKind.trackpad);
        await tester.sendEventToBinding(pad.panZoomStart(at));
        await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: by));
        await tester.sendEventToBinding(pad.panZoomEnd());
        await frames(tester);
        expect(tester.getCenter(box) - before, offsetMoreOrLessEquals(by, epsilon: .01), reason: button);
        expect((core.audioState().mode, find.byType(Dialog).evaluate().length), (core.AudioMode.idle, 0), reason: button);
      }
    }
  });

  testWidgets('recorder background releases a pen on touch-kind cancel and accepts immediate retry', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    final blank = tester.getCenter(find.byKey(ValueKey('recorder-$id')));
    final pen = TestPointer(98, PointerDeviceKind.stylus);
    await tester.sendEventToBinding(pen.down(blank));
    await tester.sendEventToBinding(pen.move(blank + const Offset(60, 0)));
    await tester.pump();
    expect(core.gestureActive(), isTrue);
    await tester.sendEventToBinding(const PointerCancelEvent(pointer: 98, kind: PointerDeviceKind.touch));
    await tester.pump();
    expect(core.gestureActive(), isFalse);
    final before = core.debugSessionStats().strokeCount;
    await tester.dragFrom(blank, const Offset(-70, 0), kind: PointerDeviceKind.stylus);
    await frames(tester);
    expect(core.debugSessionStats().strokeCount, before + BigInt.one);
    expect(core.gestureActive(), isFalse);
  });

  testWidgets('pen activates each recorder control once and cancel allows immediate retry', (tester) async {
    final actions = <String>[];
    Future<void> show(core.AudioMode mode, {int length = 0, bool replacing = false}) async {
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Material(child: Center(child: RecorderBox(
        id: 7, mode: mode, samples: BigInt.zero, length: BigInt.from(length), missing: false,
        onRecord: () => actions.add(replacing ? 'Replace' : 'Record'), onMain: () => actions.add(mode.name),
        onSeek: (at) => actions.add('seek $at'), onImport: () => actions.add('Import'),
        onKeep: replacing ? () => actions.add('Keep') : null,
      )))));
    }
    const pen = PointerDeviceKind.stylus;
    Future<void> tapPen(Finder target) => tester.tapAt(tester.getCenter(target), kind: pen);
    Finder button(String name) => find.byKey(ValueKey('recorder-$name-7'));
    Future<void> ignored(Finder target) async {
      final at = tester.getCenter(target);
      final before = actions.length;
      await tester.tapAt(at, kind: PointerDeviceKind.invertedStylus);
      for (final buttons in [
        kPrimaryStylusButton, kPrimaryButton | kPrimaryStylusButton,
        kSecondaryStylusButton, kPrimaryButton | kSecondaryStylusButton,
      ]) {
        final side = await tester.startGesture(at, kind: pen, buttons: buttons);
        await side.up();
      }
      expect(actions.length, before);
    }
    await show(core.AudioMode.idle);
    final cancelled = await tester.startGesture(tester.getCenter(button('record')), kind: pen);
    await cancelled.cancel();
    await ignored(button('record'));
    await tapPen(button('record'));
    await tapPen(button('import'));
    await show(core.AudioMode.recording);
    await tapPen(button('stop'));
    await show(core.AudioMode.idle, length: 100);
    await tapPen(button('play'));
    await show(core.AudioMode.playing, length: 100);
    await tapPen(button('pause'));
    final seek = await tester.startGesture(tester.getCenter(button('seek')), kind: pen);
    await tester.pump(const Duration(milliseconds: 150));
    await seek.cancel();
    await ignored(button('seek'));
    await tapPen(button('seek'));
    expect(actions, ['Record', 'Import', 'recording', 'idle', 'playing', 'seek 50']);
    for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
      final track = tester.getRect(button('seek'));
      final before = actions.length;
      await tester.tapAt(track.center, kind: kind);
      expect(actions.length, before + 1);
      expect(actions.last, 'seek 50');
      await tester.tapAt(track.centerLeft + Offset(track.width * .2, 0), kind: kind);
      expect(actions.last, 'seek 20');
      await tester.dragFrom(track.center, Offset(track.width, 0), kind: kind);
      expect(actions.last, 'seek 100');
    }
    final beforeReplace = actions.length;
    await show(core.AudioMode.idle, length: 100, replacing: true);
    await ignored(find.text('Keep original'));
    await ignored(find.text('Replace audio'));
    await tapPen(find.text('Keep original'));
    await tapPen(find.text('Replace audio'));
    expect(actions.skip(beforeReplace), ['Keep', 'Replace']);
  });

  testWidgets('denial and a late grant after interruption leave the recorder ready for a fresh request', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('permission-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(_audioTimeout));
    final messenger = tester.binding.defaultBinaryMessenger;
    const microphone = MethodChannel('canvelis/microphone');
    final pending = Completer<bool>();
    var requests = 0;
    messenger.setMockMethodCallHandler(microphone, (call) async {
      expect(call.method, 'request');
      requests++;
      if (requests == 2) return pending.future;
      return requests == 3;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(microphone, null));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    final record = find.byKey(ValueKey('recorder-record-$id'));
    await tester.tapAt(tester.getCenter(record), kind: PointerDeviceKind.stylus);
    const declined = 'Microphone access declined';
    await pumpUntilFound(tester, find.text(declined));
    expect(requests, 1);
    expect(core.audioState().error, declined);
    expect(core.audioState().mode, core.AudioMode.idle);
    expect(core.recorderSound(id: id), isNull);
    await tester.tapAt(tester.getCenter(record), kind: PointerDeviceKind.stylus);
    await pumpUntil(tester, () => requests == 2, waitingFor: 'pending microphone permission');
    expect(core.audioState().mode, core.AudioMode.asking);
    await tester.tapAt(tester.getCenter(record), kind: PointerDeviceKind.stylus);
    await frames(tester);
    expect(requests, 2);
    await interruptRecorder(tester);
    pending.complete(true);
    await frames(tester);
    expect(core.audioState().mode, core.AudioMode.idle);
    expect(core.recorderSound(id: id), isNull);
    expect(folder.listSync(), isEmpty);

    await tester.tapAt(tester.getCenter(record), kind: PointerDeviceKind.stylus);
    await pumpUntilFound(tester, find.byKey(ValueKey('recorder-stop-$id')));
    await pumpUntil(tester, () => core.audioState().samples > BigInt.zero);
    expect(core.audioState().mode, core.AudioMode.recording);
    expect(requests, 3);
    await tester.tapAt(tester.getCenter(find.byKey(ValueKey('recorder-stop-$id'))), kind: PointerDeviceKind.stylus);
    await settleAudio(tester, core.AudioMode.idle);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    final (name, samples) = core.recorderSound(id: id)!;
    expect(samples, greaterThan(BigInt.zero));
    expect(await tester.runAsync(() => core.soundSamples(path: '${folder.path}/Sounds/$name').timeout(_audioTimeout)), samples);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Laser gestures reach the recorder and leave Stop accessible', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('laser-tool-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(_audioTimeout));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.recording);
    await tester.tap(find.byKey(const ValueKey('dock-tip-laser')));
    await frames(tester);
    final pointer = await tester.startGesture(const Offset(220, 240), kind: PointerDeviceKind.stylus);
    await pointer.moveTo(const Offset(320, 260));
    await pointer.up();
    final at = core.audioState().samples;
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('recorder-stop-away')));
    await settleAudio(tester, core.AudioMode.idle);
    final key = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.from(16667)).pinnedEmbeds.single.sound!.$1;
    final events = core.laserReplay(key: key, at: at);
    expect(events.map((e) => e.$1), [0, 1, 2]);
    expect(events[1].$3, 320);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
  });

  testWidgets('reopened ordinary highlight waits for the actual movement sample', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('highlight-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(_audioTimeout));
    Future<T> run<T extends Object>(Future<T> Function() operation) async =>
        (await tester.runAsync(() => operation().timeout(_audioTimeout)))!;
    core.newCanvas();
    final interval = BigInt.from(16667);
    core.frame(width: 1280, height: 800, frameIntervalUs: interval);
    final id = core.addRecorder()!;
    final key = BigInt.one;
    final ask = await run(() => core.pressRecord(id: id));
    final state = await run(() => core.answerRecord(request: ask.request, allow: true, folder: folder.path, key: key));
    expect(state.mode, core.AudioMode.recording);
    expect(core.setRecorderSound(id: id, key: key, samples: BigInt.zero), isTrue);
    core.setTool(tool: core.Tool.highlight);
    core.pointerDown(id: key, x: 120, y: 150, tUs: BigInt.zero);
    final target = core.audioState().samples + BigInt.from(9600);
    await pumpUntil(tester, () => core.audioState().samples >= target);
    for (var i = 1; i <= 10; i++) {
      core.pointerMove(id: key, x: 120.0 + i * 10, y: 150, tUs: BigInt.from(200000 + i));
    }
    core.pointerUp(id: key, tUs: BigInt.from(210000));
    final undo = core.debugSessionStats().undoLen;
    Future<List<int>> saveTake() => run(() => core.saveDocument(canvasId: List.filled(16, 7)));
    expect((await saveTake())[4], 19);
    core.recordLaser(phase: 8, x: 240, y: 180);
    expect((await saveTake())[4], 21);
    final held = core.audioState().samples + BigInt.from(960);
    await pumpUntil(tester, () => core.audioState().samples > held);
    core.recordLaser(phase: 9, x: 340, y: 180);
    core.recordLaser(phase: 10, x: 0, y: 0);
    final released = core.audioState().samples;
    final fade = released + BigInt.from(31200);
    await pumpUntil(tester, () => core.audioState().samples > released + BigInt.from(48000));
    final end = await run(core.stopAudio);
    expect(core.debugSessionStats().undoLen, undo);
    expect(core.finishSound(key: key, samples: end.samples), isTrue);
    final bytes = await saveTake();
    expect(bytes[4], 21);
    core.newCanvas();
    await run(() => core.openDocument(bytes: bytes));
    expect((await saveTake())[4], 21);
    final view = core.frame(width: 1280, height: 800, frameIntervalUs: interval, replay: (id, key));
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    final ink = core.replayLayerPaths(group: view.replay!.single.index).single;
    expect(ink.highlight, isTrue);
    final replay = InkReplay();
    addTearDown(replay.dispose);
    final prefixes = <int>[];
    final layer = replay.layer(view, view, target - BigInt.from(960), const Color(0xffdb4000),
        HighlighterOverlap.blend, (group, prefix) {
      if (prefix != null) prefixes.add(prefix.$2);
      return core.replayLayerPaths(group: group, prefix: prefix);
    });
    await tester.pumpWidget(Stack(alignment: Alignment.topLeft, children: [?layer]));
    expect(prefixes, [1]);
    final path = '${folder.path}/${core.recorderSound(id: id)!.$1}';
    await run(() => core.playAudio(id: id, path: path, at: BigInt.zero));
    expect((await run(core.pauseAudio)).mode, core.AudioMode.paused);
    for (final (at, phases) in [(fade, [8, 9, 10]), (held, [8]), (fade, [8, 9, 10])]) {
      final seek = await run(() => core.seekAudio(at: at));
      expect(seek.samples, at);
      expect(core.laserReplay(key: key, at: seek.samples).map((e) => e.$1), phases);
    }
    await run(() => core.playAudio(id: id, path: path, at: held));
    await pumpUntil(tester, () => core.audioState().samples > released);
    expect((await run(core.stopAudio)).mode, core.AudioMode.idle);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
  });

  testWidgets('reopened replay preserves white and yellow crossing order across groups and seeks', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('crossing-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(_audioTimeout));
    Future<T> run<T extends Object>(Future<T> Function() operation) async =>
        (await tester.runAsync(() => operation().timeout(_audioTimeout)))!;
    core.newCanvas();
    final interval = BigInt.from(16667);
    core.frame(width: 800, height: 600, frameIntervalUs: interval);
    final id = core.addRecorder()!;
    final key = BigInt.one;
    const yellow = 0xfff5c518, white = 0xffffffff;
    var time = 0;
    void line(int color, double x, double y, double dx, double dy) {
      core.setHighlighterStyle(color: color, widthPx: 12);
      core.pointerDown(id: key, x: x, y: y, tUs: BigInt.from(time += 10000));
      for (var n = 1; n <= 10; n++) {
        core.pointerMove(id: key, x: x + n * dx, y: y + n * dy, tUs: BigInt.from(time += 10000));
      }
      core.pointerUp(id: key, tUs: BigInt.from(time += 10000));
    }

    final ask = await run(() => core.pressRecord(id: id));
    final state = await run(() => core.answerRecord(request: ask.request, allow: true, folder: folder.path, key: key));
    expect(state.mode, core.AudioMode.recording);
    expect(core.setRecorderSound(id: id, key: key, samples: BigInt.zero), isTrue);
    await pumpUntil(tester, () => core.audioState().samples >= BigInt.from(1920));
    core.setTool(tool: core.Tool.highlight);
    line(yellow, 160, 150, 14, 0);
    line(white, 160, 200, 14, 0);
    final past = core.audioState().samples + BigInt.from(19200);
    await pumpUntil(tester, () => core.audioState().samples >= past);
    final end = await run(core.stopAudio);
    expect(core.finishSound(key: key, samples: end.samples), isTrue);
    line(white, 190, 120, 0, 6);
    for (var i = 0; i < 61; i++) {
      line(yellow, 180.0 + i, 65, 0, 2);
    }
    line(yellow, 250, 120, 0, 11);
    line(white, 280, 120, 0, 6);
    final mixed = await run(() => core.saveDocument(canvasId: List.filled(16, 7)));
    core.newCanvas();
    await run(() => core.openDocument(bytes: mixed));
    expect(core.debugSessionStats().strokeCount, BigInt.from(66));
    final replay = InkReplay();
    addTearDown(replay.dispose);
    final presenter = FlutterPresenter();
    addTearDown(presenter.dispose);
    final boundary = GlobalKey();
    var groups = <int>[];
    Future<List<int>> blues(BigInt? sample) async {
      final frame = core.frame(width: 800, height: 600, frameIntervalUs: interval, replay: sample == null ? null : (id, key));
      if (sample != null) groups = frame.replay!.map((group) => group.first).toList();
      presenter.update(frame);
      final overlay = replay.layer(frame, frame, sample, const Color(0xffdb4000), HighlighterOverlap.blend,
          (group, prefix) => core.replayLayerPaths(group: group, prefix: prefix), take: key);
      await tester.pumpWidget(Center(child: RepaintBoundary(key: boundary, child: SizedBox(width: 800, height: 600,
        child: Stack(alignment: Alignment.topLeft, fit: StackFit.expand, children: [
          CustomPaint(painter: CanvasPainter(frame, presenter)), ?overlay,
        ])))));
      final image = (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
      final data = (await tester.runAsync(() => image.toByteData()))!;
      image.dispose();
      return [
        for (final (x, y) in [(190, 150), (220, 150), (250, 150), (280, 150), (250, 200), (210, 75)])
          data.getUint8((y * 800 + x) * 4 + 2),
      ];
    }

    final ordinary = await blues(null);
    for (final i in [0, 3]) {
      expect(ordinary[i], greaterThan(ordinary[1] + 20));
    }
    expect(ordinary[2], closeTo(ordinary[1], 2));
    expect(ordinary[4], closeTo(ordinary[1], 2));
    final before = await blues(BigInt.zero);
    expect(before[1], greaterThan(ordinary[1] + 20));
    expect(before[2], closeTo(ordinary[2], 2));
    expect(before[5], closeTo(ordinary[5], 2));
    for (final at in [past - BigInt.from(18000), past, BigInt.zero, past]) {
      final actual = await blues(at);
      final expected = at == BigInt.zero ? before : ordinary;
      for (var i = 0; i < actual.length; i++) {
        expect(actual[i], closeTo(expected[i], 2), reason: 'sample $at pixel $i');
      }
    }
    expect(groups, [0, 64]);
    expect(await blues(null), ordinary);
  });

  testWidgets('laser follows the saved audio clock across seeks without adding ink or undo steps', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('laser-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(_audioTimeout));
    core.newCanvas();
    final interval = BigInt.from(16667);
    core.frame(width: 1280, height: 800, frameIntervalUs: interval);
    Future<T> run<T extends Object>(Future<T> Function() operation) async =>
        (await tester.runAsync(() => operation().timeout(_audioTimeout)))!;
    Future<int> record(BigInt key) async {
      final id = core.addRecorder()!;
      final ask = await run(() => core.pressRecord(id: id));
      final state = await run(() => core.answerRecord(request: ask.request, allow: true, folder: folder.path, key: key));
      expect(state.mode, core.AudioMode.recording);
      expect(core.setRecorderSound(id: id, key: key, samples: BigInt.zero), isTrue);
      await pumpUntil(tester, () => core.audioState().samples > BigInt.zero);
      return id;
    }

    Future<BigInt> stop(BigInt key) async {
      final end = await run(core.stopAudio);
      expect(end.mode, core.AudioMode.idle);
      expect(core.finishSound(key: key, samples: end.samples), isTrue);
      return end.samples;
    }

    final key = BigInt.one;
    final id = await record(key);
    final down = core.audioState().samples;
    core.pointerDown(id: BigInt.one, x: 200, y: 150, tUs: BigInt.zero);
    final target = core.audioState().samples + BigInt.from(960);
    await pumpUntil(tester, () => core.audioState().samples >= target);
    core.pointerMove(id: BigInt.one, x: 300, y: 160, tUs: BigInt.from(20000));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(30000));
    final undo = core.debugSessionStats().undoLen;
    final before = core.audioState().samples;
    core.recordLaser(phase: 0, x: 220, y: 240);
    final start = core.audioState().samples;
    await pumpUntil(tester, () => core.audioState().samples > start);
    final middle = core.audioState().samples;
    await pumpUntil(tester, () => core.audioState().samples > middle);
    final move = core.audioState().samples;
    core.recordLaser(phase: 1, x: 320, y: 260);
    core.recordLaser(phase: 2, x: 0, y: 0);
    final released = core.audioState().samples + BigInt.from(960);
    await pumpUntil(tester, () => core.audioState().samples > released + BigInt.from(15360));
    final length = await stop(key);
    expect(core.debugSessionStats().undoLen, undo);
    final trail = core.laserReplay(key: key, at: released);
    expect(trail.map((e) => e.$1), [0, 1, 2]);
    expect(trail.first.$2, allOf(greaterThanOrEqualTo(before), lessThanOrEqualTo(middle)));
    expect(trail[1].$2, allOf(greaterThanOrEqualTo(move), lessThanOrEqualTo(trail.last.$2)));
    expect(trail.take(2).map((e) => (e.$3, e.$4)), [(220.0, 240.0), (320.0, 260.0)]);

    final other = BigInt.two;
    await record(other);
    core.recordLaser(phase: 0, x: 100, y: 100);
    final active = core.audioState().samples + BigInt.from(960);
    await pumpUntil(tester, () => core.audioState().samples > active);
    core.recordLaser(phase: 3, x: 0, y: 0);
    final cancelled = await stop(other);
    expect(core.laserReplay(key: other, at: active).single.$3, 100);
    expect(core.laserReplay(key: other, at: cancelled), isEmpty);
    final bytes = await run(() => core.saveDocument(canvasId: List.filled(16, 7)));
    expect(bytes[4], 19);
    core.newCanvas();
    await run(() => core.openDocument(bytes: bytes));
    final frame = core.frame(width: 1280, height: 800, frameIntervalUs: interval, replay: (id, key));
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    final ink = core.replayLayerPaths(group: frame.replay!.single.index).single;
    expect(ink.start, greaterThanOrEqualTo(down));
    expect(ink.end, greaterThan(ink.start));
    expect(ink.end, allOf(greaterThanOrEqualTo(target), lessThanOrEqualTo(trail.first.$2)));
    expect(core.laserReplay(key: other, at: cancelled), isEmpty);
    final path = '${folder.path}/${core.recorderSound(id: id)!.$1}';
    await run(() => core.playAudio(id: id, path: path, at: BigInt.zero));
    expect((await run(core.pauseAudio)).mode, core.AudioMode.paused);
    for (final (at, count) in [(released, 3), (trail.first.$2 - BigInt.one, 0), (middle, 1), (released, 3), (length, 0)]) {
      final seek = await run(() => core.seekAudio(at: at));
      expect(seek.samples, at);
      expect(core.laserReplay(key: key, at: seek.samples), trail.take(count));
    }
  });

  testWidgets('capture across edits and saves reopens with ordered ink and resumes replay after interruption', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('ink-capture-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(_audioTimeout));
    final settings = DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true);
    await openCanvas(tester, settings: settings);
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await pumpUntilFound(tester, find.byKey(ValueKey('recorder-stop-$id')));
    final owner = core.audioState().request;
    var previous = BigInt.zero;
    BigInt capture(String phase) {
      final state = core.audioState();
      final detail = '$phase, owner=$owner, request=${state.request}, id=${state.id}, '
          'samples=${state.samples}, previous=$previous, error=${state.error}';
      expect(state.mode, core.AudioMode.recording, reason: detail);
      expect(state.id, id, reason: detail);
      expect(state.request, owner, reason: detail);
      expect(state.error, isNull, reason: detail);
      expect(state.samples, greaterThanOrEqualTo(previous), reason: detail);
      return previous = state.samples;
    }

    final canvasId = List.filled(16, 7);
    Future<List<int>> snapshot() async =>
        (await tester.runAsync(() => core.saveDocument(canvasId: canvasId).timeout(_audioTimeout)))!;
    final saves = <(int, List<int>)>[];
    final windows = <(BigInt, BigInt)>[];
    const color = 0xff234500;
    const count = 72;
    for (var i = 0; i < count; i++) {
      final pointer = BigInt.from(i + 1);
      final y = 150.0 + i * 3;
      final time = BigInt.from(i * 40000);
      core.setPenStyle(color: color + i, widthPx: 2);
      final before = capture('before stroke $i');
      core.pointerDown(id: pointer, x: 200, y: y, tUs: time);
      final target = capture('down $i') + BigInt.from(960);
      await pumpUntil(tester, () => capture('stroke $i, target=$target') >= target,
          waitingFor: 'capture during stroke $i');
      if (i == 0) {
        for (var j = 1; j < 20; j++) {
          core.pointerMove(id: pointer, x: 200.0 + j * 5, y: y + (j % 4) * 4, tUs: time + BigInt.from(j * 1000));
        }
      }
      core.pointerMove(id: pointer, x: 300, y: y + 10, tUs: time + BigInt.from(20000));
      core.pointerUp(id: pointer, tUs: time + BigInt.from(30000));
      windows.add((before, target));
      if ((i + 1) % 12 == 0) {
        final outward = (i + 1) % 24 != 0;
        core.pan(dx: outward ? 10 : -10, dy: outward ? 5 : -5);
        core.zoomAt(x: 640, y: 400, factor: outward ? 1.1 : 1 / 1.1);
        coreChanged(tester);
        await frames(tester);
        saves.add((i + 1, await snapshot()));
        capture('saved after stroke $i');
      }
    }
    await tester.tap(find.byKey(ValueKey('recorder-stop-$id')));
    await pumpUntil(tester, () => (core.recorderSound(id: id)?.$2 ?? BigInt.zero) > BigInt.zero);
    expect(core.audioState().mode, core.AudioMode.idle);
    final (name, length) = core.recorderSound(id: id)!;
    final path = '${folder.path}/Sounds/$name';
    expect(await tester.runAsync(() => core.soundSamples(path: path).timeout(_audioTimeout)), length);
    await tester.pumpWidget(const SizedBox.shrink());
    saves.add((count, await snapshot()));
    final key = BigInt.parse(name.split(' ').last.split('.').first, radix: 16);
    final saved = <core.ReplayStroke>[];
    for (final (size, bytes) in saves) {
      core.newCanvas();
      expect(await tester.runAsync(() => core.openDocument(bytes: bytes).timeout(_audioTimeout)), canvasId);
      expect(core.recorderSound(id: id)!.$1, name);
      expect(core.debugSessionStats().strokeCount, BigInt.from(size));
      final frame = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.from(16667), replay: (id, key));
      final strokes = [for (final group in frame.replay!) ...core.replayLayerPaths(group: group.index)];
      expect(strokes, hasLength(size));
      for (final (i, stroke) in strokes.indexed) {
        expect(stroke.color, color + i);
        expect(stroke.points, isNotEmpty);
        expect(stroke.start, greaterThanOrEqualTo(windows[i].$1));
        expect(stroke.end, greaterThanOrEqualTo(windows[i].$2));
        expect(stroke.end, greaterThan(stroke.start));
        expect(stroke.end, lessThanOrEqualTo(length));
        if (i > 0) expect(stroke.start, greaterThanOrEqualTo(strokes[i - 1].end));
        if (i == saved.length) {
          saved.add(stroke);
        } else {
          expect((stroke.start, stroke.end, stroke.count), (saved[i].start, saved[i].end, saved[i].count));
          expect(stroke.contours, saved[i].contours);
        }
      }
    }
    expect(core.recorderSound(id: id), (name, length));
    await checkSeekPixels(tester, id, key, saved.first);
    core.clearReplay();
    await openCanvas(tester, blank: false, settings: settings);
    final play = find.byKey(ValueKey('recorder-play-$id'));
    final pause = find.byKey(ValueKey('recorder-pause-$id'));
    final replay = find.byKey(const ValueKey('ink-replay'));
    RecorderBox box() => tester.widget<RecorderBox>(find.byKey(ValueKey('recorder-$id')));
    await tester.tapAt(tester.getCenter(play), kind: PointerDeviceKind.stylus);
    await pumpUntilFound(tester, pause);
    await tester.tapAt(tester.getCenter(pause), kind: PointerDeviceKind.stylus);
    await pumpUntil(tester, () => box().mode == core.AudioMode.paused);
    for (final index in [64, 12]) {
      final start = saved[index].start;
      box().onSeek(start);
      await pumpUntil(tester, () => box().samples == start && core.audioState().samples == start);
      expect(core.audioState().mode, core.AudioMode.paused);
      expect(replay, findsOneWidget);
      int visible(core.ReplayStroke stroke) =>
          replayCount(stroke.start.toInt(), stroke.end.toInt(), stroke.count, box().samples.toInt());
      expect(visible(saved[index]), 1);
      expect(visible(saved[index + 1]), 0);
    }
    await tester.tap(play);
    await pumpUntil(tester, () => core.audioState().samples > saved[12].end);
    expect(core.audioState().mode, core.AudioMode.playing);
    await interruptRecorder(tester);
    await pumpUntilGone(tester, replay);
    expect(core.recorderSound(id: id), (name, length));
    box().onSeek(saved[24].start);
    await frames(tester);
    expect(box().samples, saved[24].start);
    await tester.tap(play);
    await pumpUntil(tester, () => core.audioState().mode == core.AudioMode.playing && core.audioState().samples > saved[24].start);
    expect(core.setFloatingEmbedState(id: id, state: core.FloatingState.minimized), isTrue);
    coreChanged(tester);
    await frames(tester);
    expect(find.byKey(ValueKey('pinned-recorder-$id')), findsNothing);
    expect(core.audioState().mode, core.AudioMode.playing);
    expect(replay, findsOneWidget);
    await pumpUntil(tester, () => core.audioState().mode == core.AudioMode.idle, waitingFor: 'playback to reach the saved end');
    expect(core.audioState().error, isNull);
    expect(core.audioState().samples, length);
    await pumpUntilGone(tester, replay);
    expect(core.debugSessionStats().strokeCount, BigInt.from(count));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('recorder controls leave the pill alone and capture survives grip, zoom and pan', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    Rect box() => tester.getRect(find.byKey(ValueKey('pinned-recorder-$id')));
    final start = box();
    expect(start.size, const Size(260, 44));
    expect(find.text('Record'), findsOneWidget);
    expect(find.text('Import'), findsOneWidget);
    expect(find.byKey(ValueKey('recorder-play-$id')), findsNothing);
    expect(tester.getSize(faceOf(id)), const Size(23, 3));
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.recording);
    expect(box(), start);
    expect(gripOf(id), findsNothing);
    await openPill(tester, id);
    expect(pillButton(id, 'Float on screen'), findsNothing);
    expect(pillButton(id, 'More'), findsOneWidget);
    expect(tester.getCenter(find.byKey(ValueKey('pinned-resize-$id'))), start.bottomRight);
    expect(tester.getCenter(find.byKey(ValueKey('pinned-scale-$id'))), start.bottomLeft);
    await tester.tap(gripOf(id));
    await settlePill(tester);
    expect(core.audioState().mode, core.AudioMode.recording);
    await openPill(tester, id);
    core.zoomAt(x: start.center.dx, y: start.center.dy, factor: 1.1);
    coreChanged(tester);
    await frames(tester);
    expect(gripOf(id), findsNothing);
    expect(core.audioState().mode, core.AudioMode.recording);
    core.pan(dx: 25, dy: 20);
    coreChanged(tester);
    await frames(tester);
    expect(core.audioState().mode, core.AudioMode.recording);
    await tester.tap(find.byKey(ValueKey('recorder-stop-$id')));
    await settleAudio(tester, core.AudioMode.idle);
    final beforePlay = box();
    expect(find.text('Import'), findsNothing);
    expect(find.byKey(ValueKey('recorder-seek-$id')), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('recorder-play-$id')));
    await settleAudio(tester, core.AudioMode.playing);
    expect(box(), beforePlay);
    expect(gripOf(id), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await settleAudio(tester, core.AudioMode.idle);
  });

  testWidgets('import rejects invalid audio and copies a playable take under a fresh name', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('import-audio-');
    addTearDown(() => folder.deleteSync(recursive: true));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    final messenger = tester.binding.defaultBinaryMessenger;
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    var source = File('${folder.path}/bad.opus')..writeAsStringSync('invalid');
    messenger.setMockMethodCallHandler(picker, (_) async => [source.path]);
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    await tester.tapAt(tester.getCenter(find.text('Import')), kind: PointerDeviceKind.stylus);
    await pumpUntilFound(tester, find.text('Choose a Canvelis recording (.opus).'));
    expect(core.recorderSound(id: id), isNull);
    expect(Directory('${folder.path}/Sounds').listSync(), isEmpty);
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.recording);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.tap(find.byKey(ValueKey('recorder-stop-$id')));
    await settleAudio(tester, core.AudioMode.idle);
    final original = core.recorderSound(id: id)!;
    source = File('${folder.path}/Sounds/${original.$1}');
    core.undo();
    coreChanged(tester);
    await frames(tester);
    await tester.tapAt(tester.getCenter(find.text('Import')), kind: PointerDeviceKind.stylus);
    await pumpUntil(tester, () => core.recorderSound(id: id) != null);
    final copy = core.recorderSound(id: id)!;
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    expect(copy.$1, isNot(original.$1));
    expect(copy.$2, original.$2);
    expect(File('${folder.path}/Sounds/${copy.$1}').readAsBytesSync(), source.readAsBytesSync());
    await frames(tester);
    await tester.tap(find.byKey(ValueKey('recorder-play-$id')));
    await settleAudio(tester, core.AudioMode.playing);
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.idle);
    expect(find.byType(Dialog), findsNothing);
    await tester.tap(find.text('Keep original'));
    await settleAudio(tester, core.AudioMode.idle);
    expect(core.recorderSound(id: id), copy);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the recorder menu and consent gate handle refusal on every target', (tester) async {
    if (skipCapture(linuxOnly: false)) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final messenger = tester.binding.defaultBinaryMessenger;
    const microphone = MethodChannel('canvelis/microphone');
    addTearDown(() => messenger.setMockMethodCallHandler(microphone, null));
    var requests = 0;
    messenger.setMockMethodCallHandler(microphone, (call) async {
      expect(call.method, 'request');
      requests++;
      return false;
    });
    for (final platform in [TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.iOS, TargetPlatform.android]) {
      debugDefaultTargetPlatformOverride = platform;
      try {
        requests = 0;
        final width = switch (platform) {
          TargetPlatform.iOS => 375.0,
          TargetPlatform.android => 820.0,
          _ => 1280.0,
        };
        await openCanvas(tester, size: Size(width, 812), settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true));
        await tester.tap(find.byKey(const ValueKey('dock-more-options')));
        await frames(tester);
        expect(find.text('Audio recorder'), findsOneWidget);
        await tester.ensureVisible(find.byKey(const ValueKey('dock-add-recorder')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('dock-add-recorder')));
        await frames(tester);
        final id = core.listEmbeds().single.id;
        await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
        await settleAudio(tester, core.AudioMode.asking);
        expect(requests, 0);
        final system = platform != TargetPlatform.linux && platform != TargetPlatform.windows;
        await tester.tap(find.text(system ? 'Allow' : 'Cancel'));
        await frames(tester);
        await settleAudio(tester, core.AudioMode.idle);
        expect(requests, system ? 1 : 0);
        expect(core.audioState().error, 'Microphone access declined');
        expect(core.recorderSound(id: id), isNull);
        expect(folder.listSync(), isEmpty);
        if (system) {
          await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
          await frames(tester);
          await settleAudio(tester, core.AudioMode.idle);
          expect(requests, 2);
          expect(core.recorderSound(id: id), isNull);
          expect(folder.listSync(), isEmpty);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });

  testWidgets('recorder, consent and stop sign follow theme changes while open', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    core.newCanvas();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    const colors = (bars: 0x00ff00, desk: 0x66ff66, text: 0xff00cc, accent: 0xff00ff);
    const palette = AppPalette('Test', colors, colors);
    final settings = DeviceSettings(canvasFolder: folder.path, penPopupShown: true);
    Future<BrandTokens> show(Brightness mode) async {
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.forPalette(palette, mode),
        themeAnimationDuration: Duration.zero,
        home: CanvasScreen(inkLayer: false, settings: settings),
      ));
      await frames(tester);
      return BrandTokens.resolve(palette, mode);
    }

    await show(Brightness.light);
    for (final button in ['dock-more-options', 'dock-add-recorder']) {
      await tester.tap(find.byKey(ValueKey(button)));
      await frames(tester);
    }
    final id = core.listEmbeds().single.id;
    final dark = await show(Brightness.dark);
    expect(tester.widget<Icon>(find.byIcon(Icons.mic_none).first).color, dark.onDanger);
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.asking);
    final light = await show(Brightness.light);
    final title = find.text('Use the microphone?');
    expect(tester.widget<Material>(find.ancestor(of: title, matching: find.byType(Material)).first).color, light.surface);
    final rich = tester.widget<RichText>(find.descendant(of: title, matching: find.byType(RichText)));
    expect(rich.text.style!.color, light.ink);
    await tester.tap(find.text('Allow'));
    await settleAudio(tester, core.AudioMode.recording);
    core.pan(dx: -1800, dy: 0);
    await frames(tester);
    final stop = find.byKey(const ValueKey('recorder-stop-away'));
    expect(stop, findsOneWidget);
    await show(Brightness.dark);
    final button = find.descendant(of: stop, matching: find.bySubtype<FilledButton>());
    expect(tester.widget<FilledButton>(button).style!.backgroundColor!.resolve({}), dark.danger);
    await tester.tap(stop);
    await settleAudio(tester, core.AudioMode.idle);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('seeking while paused restores ink at the end and after deletion', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    for (final button in ['dock-more-options', 'dock-add-recorder']) {
      await tester.tap(find.byKey(ValueKey(button)));
      await frames(tester);
    }
    final id = core.listEmbeds().single.id;
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.recording);
    final pen = await tester.startGesture(const Offset(220, 220), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(100, 30));
    await frames(tester);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 90)));
    await pen.up();
    await tester.tap(find.byKey(ValueKey('recorder-stop-$id')));
    await settleAudio(tester, core.AudioMode.idle);
    final seek = find.byKey(ValueKey('recorder-seek-$id'));
    final replay = find.byKey(const ValueKey('ink-replay'));
    expect(replay, findsNothing);
    await tester.tapAt(tester.getCenter(seek), kind: PointerDeviceKind.stylus);
    await frames(tester);
    expect(replay, findsOneWidget);
    await tester.drag(seek, const Offset(90, 0), kind: PointerDeviceKind.stylus);
    await frames(tester);
    expect(replay, findsNothing);
    await tester.tapAt(tester.getCenter(seek), kind: PointerDeviceKind.stylus);
    await frames(tester);
    expect(replay, findsOneWidget);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    core.deleteEmbed(id: id);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await frames(tester);
    expect(replay, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('closing while recording commits the stroke under the pen and its time', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    for (final button in ['dock-more-options', 'dock-add-recorder']) {
      await tester.tap(find.byKey(ValueKey(button)));
      await frames(tester);
    }
    final id = core.listEmbeds().single.id;
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await settleAudio(tester, core.AudioMode.recording);
    await pillAction(tester, id, 'Minimize to Embeds');
    await frames(tester);
    expect(find.byKey(const ValueKey('recorder-stop-away')).hitTestable(), findsOneWidget);
    final pen = await tester.startGesture(const Offset(220, 220), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(100, 30));
    await frames(tester);
    final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter).whereType<CanvasPainter>().single;
    expect(painter.presentedFrame!.activeTransform, isNotNull);
    final held = core.audioState().samples;
    await pumpUntil(tester, () {
      final state = core.audioState();
      expect(state.mode, core.AudioMode.recording);
      expect(state.id, id);
      return state.samples > held;
    }, waitingFor: 'capture progress with the pen held before close');
    final beforeClose = core.audioState().samples;
    final screen = tester.state(find.byType(CanvasScreen)) as WidgetsBindingObserver;
    await tester.runAsync(screen.didRequestAppExit);
    await settleAudio(tester, core.AudioMode.idle);
    await pen.up();
    final (name, length) = core.recorderSound(id: id)!;
    final key = BigInt.parse(name.split(' ').last.split('.').first, radix: 16);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      final bytes = await core.saveDocument(canvasId: List.filled(16, 1));
      await core.openDocument(bytes: bytes);
    });
    final frame = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.from(16667), replay: (id, key));
    final stroke = core.replayLayerPaths(group: frame.replay!.single.index).single;
    expect(stroke.start, lessThanOrEqualTo(held));
    expect(stroke.end, greaterThanOrEqualTo(beforeClose));
    expect(stroke.end, greaterThan(stroke.start));
    expect(stroke.end, lessThanOrEqualTo(length));
  });

  testWidgets('desktop focus loss keeps recording and hidden stop saves without frames', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('dock-add-recorder')));
    await frames(tester);
    final id = core.listEmbeds().single.id;
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await frames(tester);
    await settleAudio(tester, core.AudioMode.recording);
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    expect(core.audioState().mode, core.AudioMode.recording);
    final end = await tester.runAsync(core.stopAudio);
    await tester.pump(const Duration(milliseconds: 500));
    expect(core.recorderSound(id: id)!.$2, end!.samples);
    expect(end.samples, greaterThan(BigInt.zero));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await frames(tester);
  });

  testWidgets('pen writes over inactive recorder space and lock saves the take', (tester) async {
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('dock-add-recorder')));
    await frames(tester);
    final id = core.listEmbeds().single.id;
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await frames(tester);
    await settleAudio(tester, core.AudioMode.recording);
    final point = tester.getCenter(find.byKey(ValueKey('recorder-stop-$id')));
    await tester.dragFrom(point, const Offset(90, 10), kind: PointerDeviceKind.stylus);
    await frames(tester);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    expect(core.audioState().mode, core.AudioMode.recording);
    final pen = await tester.startGesture(tester.getCenter(find.text('Recording…')), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(90, 10));
    await pen.up();
    await frames(tester);
    expect(core.debugSessionStats().strokeCount, greaterThan(BigInt.zero));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await frames(tester);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    expect(core.audioState().mode, core.AudioMode.recording);
    core.redo();
    await frames(tester);
    expect(core.audioState().mode, core.AudioMode.recording);
    await tester.runAsync(() async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'canvelis/recorder', const StandardMethodCodec().encodeMethodCall(const MethodCall('stop')), (_) {});
    });
    await settleAudio(tester, core.AudioMode.idle);
    expect(core.recorderSound(id: id)!.$2, greaterThan(BigInt.zero));
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await frames(tester);
    expect(find.byType(Dialog), findsNothing);
    await tester.tap(find.text('Keep original'));
    await frames(tester);
    expect(core.audioState().mode, core.AudioMode.idle);
  });

  testWidgets('undo during replacement keeps both takes', (tester) async {
    expect(DeviceSettings.fromJson({}).microphoneAllowed, isFalse);
    if (skipCapture()) return;
    final folder = Directory.systemTemp.createTempSync('recorder-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final settings = DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true);
    await openCanvas(tester, settings: DeviceSettings.fromJson(settings.toJson()));
    Future<void> tap(String key) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await frames(tester);
    }
    await tap('dock-more-options');
    await tap('dock-add-recorder');
    final id = core.listEmbeds().single.id;
    await tap('recorder-record-$id');
    await settleAudio(tester, core.AudioMode.recording);
    await tap('recorder-stop-$id');
    await settleAudio(tester, core.AudioMode.idle);
    final old = core.recorderSound(id: id)!;
    await tap('recorder-record-$id');
    final embed = find.byKey(ValueKey('recorder-$id'));
    expect(find.descendant(of: embed, matching: find.text('Keep original')), findsOneWidget);
    expect(find.descendant(of: embed, matching: find.text('Replace audio')), findsOneWidget);
    expect(find.byKey(ValueKey('recorder-play-$id')), findsNothing);
    expect(find.byKey(ValueKey('recorder-record-$id')), findsNothing);
    expect(find.byKey(ValueKey('recorder-seek-$id')), findsNothing);
    await tester.tapAt(tester.getCenter(find.text('Keep original')), kind: PointerDeviceKind.stylus);
    await frames(tester);
    expect(core.recorderSound(id: id), old);
    await tap('recorder-record-$id');
    expect(core.audioState().mode, core.AudioMode.idle);
    await tester.tapAt(tester.getCenter(find.text('Replace audio')), kind: PointerDeviceKind.stylus);
    await frames(tester);
    await settleAudio(tester, core.AudioMode.recording);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    final name = core.recorderSound(id: id)!.$1;
    expect(name, isNot(old.$1));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await frames(tester);
    await settleAudio(tester, core.AudioMode.idle);
    expect(core.recorderSound(id: id), old);
    core.redo();
    final restored = core.recorderSound(id: id)!;
    expect(restored.$1, name);
    expect(restored.$2, greaterThan(BigInt.zero));
  });

  for (final width in [375, 820, 1280]) {
    for (final dark in [false, true]) {
      final label = '$width-${dark ? 'dark' : 'light'}';
      testWidgets('recorder $label', (tester) async {
        final folder = Directory.systemTemp.createTempSync('recorder-');
        addTearDown(() => folder.deleteSync(recursive: true));
        final size = Size(width.toDouble(), 812);
        final settings = DeviceSettings(canvasFolder: folder.path, zoomGaugePosition: ZoomGaugePosition.off, penPopupShown: true);
        await openCanvas(tester, size: size, dark: dark, settings: settings);
        Future<void> tap(String key) async {
          final button = find.byKey(ValueKey(key));
          await tester.ensureVisible(button);
          await tester.pump();
          await tester.tap(button);
          await frames(tester);
        }
        await tap('dock-more-options');
        await tap('dock-add-recorder');
        final id = core.listEmbeds().single.id;
        expect(core.listEmbeds().single.kind, core.EmbedKind.sound);
        await keep(tester, '$label-idle');
        await tap('recorder-record-$id');
        await settleAudio(tester, core.AudioMode.asking);
        expect(find.text('Use the microphone?'), findsOneWidget);
        expect(folder.listSync(), isEmpty);
        await keep(tester, '$label-consent');
        if (!core.silentAudio()) {
          await tester.tap(find.text('Cancel'));
          await frames(tester);
          await settleAudio(tester, core.AudioMode.idle);
          expect(folder.listSync(), isEmpty);
          return;
        }
        await tester.tap(find.text('Allow'));
        await frames(tester);
        await settleAudio(tester, core.AudioMode.recording);
        await keep(tester, '$label-recording');
        core.pan(dx: -1800, dy: 0);
        await frames(tester);
        expect(find.byKey(const ValueKey('recorder-stop-away')), findsOneWidget);
        await keep(tester, '$label-away');
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1200)));
        await tap('recorder-stop-away');
        await settleAudio(tester, core.AudioMode.idle);
        final (name, length) = core.recorderSound(id: id)!;
        expect(length, greaterThan(BigInt.from(48000)));
        core.pan(dx: 1800, dy: 0);
        tester.binding.handleMetricsChanged();
        await frames(tester);
        await tap('recorder-play-$id');
        await settleAudio(tester, core.AudioMode.playing);
        await keep(tester, '$label-playing');
        await tap('recorder-pause-$id');
        await settleAudio(tester, core.AudioMode.paused);
        await tester.drag(find.byKey(ValueKey('recorder-seek-$id')), const Offset(30, 0));
        await settleAudio(tester, core.AudioMode.paused);
        expect(core.audioState().samples, greaterThan(length ~/ BigInt.two));
        await keep(tester, '$label-paused');
        await tap('recorder-record-$id');
        await settleAudio(tester, core.AudioMode.idle);
        final recorder = find.byKey(ValueKey('pinned-recorder-$id'));
        expect(tester.getCenter(faceOf(id)).dx, closeTo(tester.getCenter(recorder).dx, .01));
        expect(pillOf(id).hitTestable(), findsOneWidget);
        await keep(tester, '$label-replace');
        await tester.tap(find.text('Keep original'));
        await frames(tester);
        expect(find.byKey(ValueKey('recorder-play-$id')), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await settleAudio(tester, core.AudioMode.idle);
        File('${folder.path}/Sounds/$name').deleteSync();
        await openCanvas(tester, blank: false, size: size, dark: dark, settings: settings);
        await settleAudio(tester, core.AudioMode.idle);
        expect(find.text('Sound file missing'), findsOneWidget);
        await keep(tester, '$label-missing');
      });
    }
  }
}
