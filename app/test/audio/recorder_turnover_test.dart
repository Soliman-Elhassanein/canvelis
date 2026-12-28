import 'dart:async';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas_screen/canvas_host.dart';
import 'package:canvelis/canvas_screen/recorder.dart';
import 'package:canvelis/embeds/recorder_box.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' show AudioMode, AudioState, EmbedFrame;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Embed extends Fake implements EmbedFrame {
  @override
  int get id => 1;

  @override
  (BigInt, BigInt) get sound => (BigInt.zero, BigInt.zero);
}

class _Take extends _Embed {
  _Take([this.key = 42]);

  final int key;

  @override
  int get id => 2;

  @override
  (BigInt, BigInt) get sound => (BigInt.from(key), BigInt.from(48000));
}

class _Engine extends RustEngine {
  _Engine(this.delayCommand);

  final bool delayCommand;
  Completer<void>? press;
  Completer<void>? pressReply;
  var answering = false;
  String? error;
  final release = Completer<void>();
  final pressModes = <AudioMode>[];
  final grants = <bool>[];
  final stops = <BigInt>[];
  var request = BigInt.zero;
  var mode = AudioMode.idle;
  var currentId = 1;
  final seekReply = Completer<void>();
  Completer<void>? pauseReply;
  final seeks = <BigInt>[];
  BigInt? get seekTarget => seeks.lastOrNull;
  BigInt? playTarget;
  var position = BigInt.zero;

  @override
  String? soundName(int id) => 'previous.opus';

  @override
  Future<AudioState> playAudio(int id, String path, BigInt at) async {
    currentId = id;
    request += BigInt.one;
    playTarget = at;
    position = at;
    mode = AudioMode.playing;
    return audioState();
  }

  @override
  Future<AudioState> pauseAudio(BigInt owner) async {
    if (owner == request) mode = AudioMode.paused;
    final reply = audioState();
    if (pauseReply case final pending?) await pending.future;
    return reply;
  }

  @override
  Future<AudioState> seekAudio(BigInt at, {BigInt? owner}) async {
    if (owner != null && owner != request) return audioState();
    seeks.add(at);
    position = at;
    final reply = AudioState(id: currentId, mode: mode, request: request, samples: at);
    if (seeks.length == 1) await seekReply.future;
    return reply;
  }

  @override
  AudioState audioState() => AudioState(id: currentId, mode: mode, request: request, samples: position, error: error);

  @override
  Future<AudioState> pressRecord(int id) async {
    if (press case final pending?) await pending.future;
    pressModes.add(mode);
    if (mode == AudioMode.recording || mode == AudioMode.asking) {
      return AudioState(id: id, mode: mode, request: request, samples: BigInt.zero, error: 'Another recording is running');
    }
    currentId = id;
    position = BigInt.zero;
    error = null;
    request += BigInt.one;
    mode = AudioMode.asking;
    final reply = audioState();
    if (request == BigInt.one && pressReply != null) await pressReply!.future;
    return reply;
  }

  @override
  (BigInt, String) newSoundName() => (request, 'take-$request.opus');

  @override
  Future<AudioState> answerRecord(BigInt request, bool allow, String folder, BigInt key) async {
    grants.add(allow);
    final first = request == BigInt.one;
    if (first) answering = true;
    if (first && delayCommand) await release.future;
    if (request == this.request && mode == AudioMode.asking) {
      mode = allow ? AudioMode.recording : AudioMode.idle;
      error = allow ? null : 'Microphone access declined';
    }
    final reply = audioState();
    if (first && !delayCommand) await release.future;
    return reply;
  }

  @override
  bool attachSound(int id, BigInt key, BigInt samples) => key == request;

  @override
  bool finishSound(BigInt key, BigInt samples) => key == request;

  @override
  Future<AudioState> stopAudioRequest(BigInt owner) async {
    if (owner != request || mode == AudioMode.idle) return audioState();
    return stopAudio();
  }

  @override
  Future<AudioState> stopAudio() async {
    stops.add(request);
    mode = AudioMode.idle;
    return audioState();
  }
}

class _Host extends Fake implements CanvasHost {
  _Host(this.engine, {FrameOwner? frames}) : frames = frames ?? (FrameOwner(redraw: () {})..shown = false);

  @override
  final _Engine engine;

  @override
  final FrameOwner frames;

  @override
  late final controller = CanvasController(engine);

  @override
  bool Function() get mounted => () => true;

  @override
  DeviceSettings get settings => const DeviceSettings(canvasFolder: '/synthetic', microphoneAllowed: true);
}

void main() {
  for (final disposeFirst in [false, true]) {
    testWidgets('ownership loss redraws only a live recorder, disposed=$disposeFirst', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('canvelis/microphone'), (_) async => true);
      final pause = Completer<void>();
      final engine = _Engine(false)..pauseReply = pause;
      late StateSetter redraw;
      final frames = FrameOwner(redraw: () => redraw(() {}));
      final first = CanvasRecorder(_Host(engine, frames: frames), () => null);
      final take = _Take();
      final play = find.byKey(const ValueKey('recorder-play-2'));
      final playing = find.byKey(const ValueKey('recorder-pause-2'));
      await tester.pumpWidget(MaterialApp(home: Center(child: StatefulBuilder(builder: (context, setState) {
        redraw = setState;
        frames.take();
        return first.box(take);
      }))));
      frames.open();
      await tester.pumpAndSettle();
      await tester.tap(play);
      await tester.pumpAndSettle();
      expect(playing, findsOneWidget);
      await tester.tap(playing);
      await tester.pumpAndSettle();
      expect(engine.mode, AudioMode.paused);
      final second = CanvasRecorder(_Host(engine), () => null);
      try {
        await second.record(_Embed());
        await tester.pumpAndSettle();
        expect(engine.mode, AudioMode.recording);
        expect(playing, findsOneWidget);
        final before = frames.counts[FrameReason.tools] ?? 0;
        if (disposeFirst) first.dispose();
        pause.complete();
        await tester.pumpAndSettle();
        if (!disposeFirst) {
          expect(playing, findsNothing);
          expect(play, findsOneWidget);
          expect(tester.widget<RecorderBox>(find.byType(RecorderBox)).mode, AudioMode.idle);
        }
        expect(frames.counts[FrameReason.tools], before + (disposeFirst ? 0 : 1));
        expect(engine.stops, isEmpty);
        expect(engine.mode, AudioMode.recording);
        await second.stop();
        expect(engine.stops, [BigInt.two]);
      } finally {
        frames.close();
        if (!disposeFirst) first.dispose();
        second.dispose();
      }
    });
  }

  testWidgets('a replacement take on the same recorder starts without the previous cue', (tester) async {
    final engine = _Engine(false);
    final recorder = CanvasRecorder(_Host(engine), () => null);
    addTearDown(recorder.dispose);
    final original = recorder.box(_Take()) as RecorderBox;
    original.onSeek(BigInt.from(9000));
    final replacement = recorder.box(_Take(43)) as RecorderBox;
    expect(replacement.mode, AudioMode.idle);
    replacement.onMain();
    await tester.pump();
    expect(engine.playTarget, BigInt.zero);
    await recorder.stop();
  });

  testWidgets('a paused seek reply cannot restore a replaced take', (tester) async {
    final engine = _Engine(false);
    final recorder = CanvasRecorder(_Host(engine), () => null);
    final take = _Take();
    RecorderBox box() => recorder.box(take) as RecorderBox;
    box().onMain();
    await tester.pump();
    box().onMain();
    await tester.pump();
    expect(box().mode, AudioMode.paused);
    box().onSeek(BigInt.from(9000));
    await tester.pump();
    expect(engine.position, BigInt.from(9000));
    await engine.playAudio(take.id, 'previous.opus', BigInt.zero);
    engine.seekReply.complete();
    await tester.pump();
    expect(box().mode, AudioMode.idle);
    recorder.dispose();
    await tester.pump();
    expect(engine.stops, isEmpty);
    expect(engine.mode, AudioMode.playing);
    expect(engine.position, BigInt.zero);
  });

  for (final (pauseLast, takeover) in [(true, false), (false, false), (true, true), (false, true)]) {
    final last = pauseLast ? 'pause' : 'seek';
    testWidgets('queued seek with delayed $last reply and takeover=$takeover', (tester) async {
      final pause = Completer<void>();
      final engine = _Engine(false)..pauseReply = pause;
      final recorder = CanvasRecorder(_Host(engine), () => null);
      final take = _Take();
      RecorderBox box() => recorder.box(take) as RecorderBox;
      final first = BigInt.from(3200);
      final latest = BigInt.from(9000);
      box().onMain();
      await tester.pump();
      box().onSeek(first);
      box().onSeek(latest);
      box().onMain();
      await tester.pump();
      expect(engine.mode, AudioMode.paused);
      expect(engine.position, first);
      (pauseLast ? engine.seekReply : pause).complete();
      await tester.pump();
      expect(box().mode, AudioMode.paused);
      expect(box().samples, pauseLast ? latest : first);
      if (takeover) await engine.playAudio(take.id, 'previous.opus', BigInt.zero);
      (pauseLast ? pause : engine.seekReply).complete();
      await tester.pump();
      if (takeover) {
        expect(box().mode, AudioMode.idle);
        expect(engine.mode, AudioMode.playing);
        expect(engine.position, BigInt.zero);
      } else {
        expect(engine.seeks, [first, latest]);
        expect(engine.position, latest);
        expect(box().mode, AudioMode.paused);
        expect(box().samples, latest);
        box().onMain();
        await tester.pump();
        expect(engine.playTarget, latest);
        expect(box().mode, AudioMode.playing);
      }
      recorder.dispose();
      await tester.pump();
      expect(engine.stops, [if (!takeover) BigInt.two]);
    });
  }

  testWidgets('a playing seek reply cannot undo pause', (tester) async {
    final engine = _Engine(false);
    final recorder = CanvasRecorder(_Host(engine), () => null);
    final take = _Take();
    RecorderBox box() => recorder.box(take) as RecorderBox;
    box().onMain();
    await tester.pump();
    box().onSeek(BigInt.from(3200));
    await tester.pump();
    box().onMain();
    await tester.pump();
    expect(box().mode, AudioMode.paused);
    engine.seekReply.complete();
    await tester.pump();
    expect(box().mode, AudioMode.paused);
    expect(box().samples, BigInt.from(3200));
    recorder.dispose();
    await tester.pump();
  });

  for (final action in ['settle', 'resume', 'dispose', 'record']) {
    testWidgets('paused seeks keep only the newest target through $action', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('canvelis/microphone'), (_) async => true);
      final engine = _Engine(false);
      final recorder = CanvasRecorder(_Host(engine), () => null);
      final take = _Take();
      RecorderBox box() => recorder.box(take) as RecorderBox;
      box().onMain();
      await tester.pump();
      box().onMain();
      await tester.pump();
      expect(box().mode, AudioMode.paused);
      final first = BigInt.from(3200);
      final latest = BigInt.from(9000);
      box().onSeek(first);
      await tester.pump();
      expect(engine.seekTarget, first);
      box().onSeek(BigInt.from(6000));
      box().onSeek(latest);
      await tester.pump();
      if (action == 'resume') box().onMain();
      if (action == 'dispose') recorder.dispose();
      if (action == 'record') await recorder.record(_Embed());
      await tester.pump();
      engine.seekReply.complete();
      await tester.pump();
      if (action == 'settle') {
        expect(box().mode, AudioMode.paused);
        expect(box().samples, latest);
        box().onMain();
        await tester.pump();
      }
      if (action == 'record') {
        expect(recorder.recording, isTrue);
        expect(engine.mode, AudioMode.recording);
      } else if (action != 'dispose') {
        expect(engine.playTarget, latest);
        expect(box().mode, AudioMode.playing);
      }
      if (action != 'dispose') recorder.dispose();
      await tester.pump();
      expect(engine.stops, [action == 'dispose' ? BigInt.one : BigInt.two]);
      expect(engine.mode, AudioMode.idle);
      expect(engine.seeks, [first, if (action == 'settle') latest]);
    });
  }

  for (final dispose in [false, true]) {
    final action = dispose ? 'dispose' : 'stop';
    testWidgets('late seek leaves the new capture owned through $action', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('canvelis/microphone'), (_) async => true);
      final engine = _Engine(false);
      final recorder = CanvasRecorder(_Host(engine), () => null);
      final take = _Take();
      (recorder.box(take) as RecorderBox).onMain();
      await tester.pump();
      expect(engine.mode, AudioMode.playing);
      (recorder.box(take) as RecorderBox).onSeek(BigInt.from(3200));
      await tester.pump();
      expect(engine.seekTarget, BigInt.from(3200));
      await recorder.record(_Embed());
      expect(recorder.recording, isTrue);
      expect(engine.request, BigInt.two);
      engine.seekReply.complete();
      await tester.pump();
      final retained = recorder.recording;
      if (!dispose) await recorder.stop();
      recorder.dispose();
      await tester.pump();
      expect(engine.stops, [BigInt.two]);
      expect(engine.mode, AudioMode.idle);
      expect(retained, isTrue);
    });
  }

  testWidgets('disposing while a denial reply is pending preserves the next take', (tester) async {
    var requests = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('canvelis/microphone'), (_) async => ++requests == 2);
    final engine = _Engine(false);
    final first = CanvasRecorder(_Host(engine), () => null);
    final denied = first.record(_Embed());
    await tester.pump();
    expect(engine.grants, [false]);
    expect(engine.mode, AudioMode.idle);
    expect(engine.error, 'Microphone access declined');
    final second = CanvasRecorder(_Host(engine), () => null);
    try {
      await second.record(_Embed());
      expect(engine.grants, [false, true]);
      expect(second.recording, isTrue);
      first.dispose();
      await tester.pump();
      engine.release.complete();
      await denied;
      expect(engine.stops, isEmpty);
      expect(engine.mode, AudioMode.recording);
      await second.stop();
      expect(engine.stops, [BigInt.two]);
      expect(engine.mode, AudioMode.idle);
    } finally {
      second.dispose();
    }
  });

  testWidgets('stop returns before a delayed press and leaves no pending request', (tester) async {
    final engine = _Engine(false);
    final press = engine.press = Completer<void>();
    final recorder = CanvasRecorder(_Host(engine), () => null);
    final recording = recorder.record(_Embed());
    var stopped = false;
    final stopping = recorder.stop().then((_) { stopped = true; });
    await tester.pump();
    expect(stopped, isTrue);
    expect(engine.pressModes, isEmpty);
    expect(engine.stops, isEmpty);
    press.complete();
    await recording;
    await stopping;
    recorder.dispose();
    await tester.pump();
    expect(engine.grants, isEmpty);
    expect(engine.mode, AudioMode.idle);
    expect(engine.stops, [BigInt.one]);
  });

  testWidgets('a late accepted press cannot cancel the replacement request', (tester) async {
    final engine = _Engine(false);
    final reply = engine.pressReply = Completer<void>();
    final recorder = CanvasRecorder(_Host(engine), () => null);
    final recording = recorder.record(_Embed());
    await tester.pump();
    expect(engine.mode, AudioMode.asking);
    recorder.dispose();
    await engine.stopAudio();
    final replacement = await engine.pressRecord(1);
    expect(replacement.request, BigInt.two);
    reply.complete();
    await recording;
    await tester.pump();
    expect(engine.grants, isEmpty);
    expect(engine.stops, [BigInt.one]);
    expect(engine.mode, AudioMode.asking);
    await engine.stopAudio();
  });

  testWidgets('a delayed press refused by a busy recorder cannot stop it', (tester) async {
    final engine = _Engine(false);
    final press = engine.press = Completer<void>();
    final recorder = CanvasRecorder(_Host(engine), () => null);
    final recording = recorder.record(_Embed());
    recorder.dispose();
    await tester.pump();
    engine.request = BigInt.one;
    engine.mode = AudioMode.recording;
    press.complete();
    await recording;
    await tester.pump();
    expect(engine.pressModes, [AudioMode.recording]);
    expect(engine.grants, isEmpty);
    expect(engine.stops, isEmpty);
    expect(engine.mode, AudioMode.recording);
  });

  testWidgets('disposing after interruption preserves the next recorder and its stop handler', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final permission = Completer<bool>();
    var requests = 0;
    messenger.setMockMethodCallHandler(const MethodChannel('canvelis/microphone'),
        (_) async => ++requests == 1 ? permission.future : true);
    final engine = _Engine(false);
    final first = CanvasRecorder(_Host(engine), () => null);
    final recording = first.record(_Embed());
    await tester.pump();
    expect(requests, 1);
    await first.stop();
    expect(engine.stops, [BigInt.one]);
    final second = CanvasRecorder(_Host(engine), () => null);
    try {
      await second.record(_Embed());
      expect(second.recording, isTrue);
      first.dispose();
      permission.complete(true);
      await recording;
      await tester.pump();
      expect(engine.grants, [true]);
      expect(engine.mode, AudioMode.recording);
      expect(engine.stops, [BigInt.one]);
      const codec = StandardMethodCodec();
      await messenger.handlePlatformMessage('canvelis/recorder',
          codec.encodeMethodCall(const MethodCall('stop')), null);
      await tester.pump();
      expect(second.recording, isFalse);
      expect(engine.mode, AudioMode.idle);
      expect(engine.stops, [BigInt.one, BigInt.two]);
    } finally {
      second.dispose();
    }
  });

  for (final delayCommand in [true, false]) {
    final delayed = delayCommand ? 'answer command' : 'recording reply';
    testWidgets('a disposed recorder with a delayed $delayed cannot stop its successor', (tester) async {
      const channel = MethodChannel('canvelis/microphone');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => true);
      final engine = _Engine(delayCommand);
      final first = CanvasRecorder(_Host(engine), () => null);
      final recording = first.record(_Embed());
      await tester.pump();
      expect(engine.pressModes, [AudioMode.idle]);
      expect(engine.grants, [true]);
      expect(engine.answering, isTrue);
      first.dispose();
      await tester.pump();
      expect(engine.stops, [BigInt.one]);

      final second = CanvasRecorder(_Host(engine), () => null);
      try {
        await second.record(_Embed());
        expect(engine.pressModes, [AudioMode.idle, AudioMode.idle]);
        expect(engine.grants, [true, true]);
        expect(second.recording, isTrue);
        engine.release.complete();
        await recording;
        expect(engine.mode, AudioMode.recording);
        expect(engine.stops, [BigInt.one]);
        await second.stop();
        expect(engine.mode, AudioMode.idle);
        expect(engine.stops, [BigInt.one, BigInt.two]);
      } finally {
        second.dispose();
      }
    });
  }
}
