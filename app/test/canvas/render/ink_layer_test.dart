import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/ink_layer.dart';
import 'package:canvelis/records.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  late RunRecords records;
  late InkLayer ink;

  Map<String, Object?> metadata({bool enabled = true, bool prediction = true}) =>
      records.metadata(refreshHz: 120, prediction: prediction, inkLayer: enabled);

  Map<String, Object?> sample({int pointer = 4, String phase = 'move',
      int time = 50000, int? commit = 90}) => {
    'pointer': pointer, 'phase': phase, 'x': 10.0, 'y': 20.0,
    'pressure': 0.5, 'time_us': time, 'arrival_us': 60, 'commit_us': commit,
  };

  Future<void> deliver(List<Map<String, Object?>> batch) async {
    final done = Completer<void>();
    channelBuffers.push('ink_layer',
      const StandardMethodCodec().encodeMethodCall(MethodCall('samples', batch)),
      (_) => done.complete());
    await done.future;
  }

  void input({int id = 1, int time = 50000,
      String phase = 'move', bool enabled = true}) {
    records.input(common: metadata(enabled: enabled), id: id, inputType: 'pen',
      arrivalUs: 70, osEventUs: time, phase: phase);
  }

  void flutterFrame({Map<int, String> inputs = const {1: 'draw'}}) {
    records.frame(common: metadata(), vsyncUs: 95, cutoffUs: 110,
      inputs: inputs, inputUs: 1, coreUs: 1, drawUs: 1, memoryBytes: null);
    records.timings([FrameTiming(vsyncStart: 95, buildStart: 100,
      buildFinish: 120, rasterStart: 130, rasterFinish: 150,
      rasterFinishWallTime: 200)]);
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    group(platform.name, () {
      setUp(() {
        debugDefaultTargetPlatformOverride = platform;
        calls.clear();
        records = RunRecords();
        binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel,
          (call) async { calls.add(call); return null; });
        ink = InkLayer(records.nativeSamples);
      });

      tearDown(() {
        ink.dispose();
        binding.defaultBinaryMessenger.setMockMethodCallHandler(InkLayer.channel, null);
        debugDefaultTargetPlatformOverride = null;
      });

      test('channel sends the three agreed commands and boolean arguments', () async {
        await ink.setEnabled(true);
        await ink.setPrediction(true);
        await ink.clear();
        await ink.setPrediction(false);
        await ink.setEnabled(false);
        expect(calls.map((call) => call.method),
          ['setEnabled', 'setPrediction', 'clear', 'setPrediction', 'setEnabled']);
        expect(calls.map((call) => call.arguments), [true, true, null, false, false]);
      });

      test('compact regions change once and clear on exit', () async {
        await ink.setEnabled(true);
        calls.clear();
        const dock = Rect.fromLTWH(56, 760, 264, 44);
        const panel = Rect.fromLTWH(20, 300, 320, 452);
        ink.followCompactControls([dock]);
        ink.followCompactControls([dock]);
        ink.followCompactControls([dock, panel]);
        ink.followCompactControls([]);
        expect(calls.map((call) => call.method), List.filled(3, 'setCompactControls'));
        expect(calls[1].arguments, [56, 760, 320, 804, 20, 300, 340, 752]);
        expect(calls.last.arguments, isEmpty);
      });

      test('the native preview skips PDF pages until they leave the screen', () async {
        await ink.setEnabled(true);
        calls.clear();
        const pages = [Rect.fromLTRB(20, 40, 600, 800)];
        ink.followPdfPages(pages);
        ink.followPdfPages(pages);
        ink.followPdfPages(const []);
        expect(calls.map((call) => call.method), ['setPdfPages', 'setPdfPages']);
        expect(calls.first.arguments, [20.0, 40.0, 600.0, 800.0]);
        expect(calls.last.arguments, isEmpty);
      });

      test('only Android receives the toolbar bottom', () async {
        await ink.setCanvasTop(96.5);
        expect(calls.map((call) => [call.method, call.arguments]),
          platform == TargetPlatform.android ? [['setCanvasTop', 96.5]] : isEmpty);
      });

      test('native pointer zero arriving first joins without a Flutter device ID', () async {
        await ink.setEnabled(true);
        await deliver([sample(pointer: 0)]);
        input();
        flutterFrame();
        expect(records.lines.where((line) => line['kind'] == 'input'), hasLength(1));
        final row = records.lines.first;
        expect(row['arrival_us'], 60);
        expect(row['handoff_us'], 90);
        expect(row['wait_us'], 50);
        expect(row['frame_id'], 0);
        expect(row['ink_layer'], platform == TargetPlatform.iOS ? 'metal' : 'front_buffer');
        expect(row['predictor'], platform == TargetPlatform.iOS ? 'apple' : 'android');
      });

      test('late native pointer zero joins without a Flutter device ID', () async {
        await ink.setEnabled(true);
        input();
        flutterFrame();
        expect(records.lines.first['handoff_us'], isNull);
        await deliver([sample(pointer: 0, commit: 160)]);
        expect(records.lines.first['arrival_us'], 60);
        expect(records.lines.first['handoff_us'], 160);
        expect(records.lines.first['wait_us'], 50);
      });

      test('event time and phase must match while native pointer is ignored', () async {
        await ink.setEnabled(true);
        input();
        await deliver([sample(time: 50001), sample(phase: 'up')]);
        expect(records.lines.first['handoff_us'], isNull);
        await deliver([sample(pointer: 5)]);
        expect(records.lines.first['handoff_us'], 90);
      });

      test('an in-flight native commit can arrive after the switch is off', () async {
        await ink.setEnabled(true);
        input();
        await ink.setEnabled(false);
        await deliver([sample()]);
        flutterFrame();
        expect(records.lines.first['handoff_us'], 90);
        expect(records.lines.first['ink_layer'],
          platform == TargetPlatform.iOS ? 'metal' : 'front_buffer');
      });

      test('missing native commits stay null even after Flutter raster finishes', () async {
        await ink.setEnabled(true);
        input();
        await deliver([sample(commit: null)]);
        flutterFrame();
        final row = jsonDecode(records.jsonLines().split('\n').first) as Map;
        expect(row['handoff_us'], isNull);
        expect((row['null_reason'] as Map)['handoff_us'], 'native commit not reported');
      });

      test('off path keeps core prediction and Flutter handoff', () async {
        input(enabled: false);
        await deliver([sample()]);
        flutterFrame();
        expect(records.lines.first['arrival_us'], 70);
        expect(records.lines.first['handoff_us'], 150);
        expect(records.lines.first['ink_layer'], 'off');
        expect(records.lines.first['predictor'], 'core');
        expect(metadata(prediction: false)['predictor'], isNull);
      });

      test('batched native history does not add duplicate core or input records', () async {
        await ink.setEnabled(true);
        input();
        await deliver([sample(time: 48000), sample(time: 49000), sample()]);
        expect(records.lines, hasLength(1));
        expect(records.lines.single['handoff_us'], 90);
      });

      test('other platforms are unsupported and make no platform calls', () async {
        ink.dispose();
        for (final platform in [TargetPlatform.linux,
            TargetPlatform.windows, TargetPlatform.macOS]) {
          debugDefaultTargetPlatformOverride = platform;
          ink = InkLayer(records.nativeSamples);
          await ink.setEnabled(true);
          await ink.setPrediction(true);
          await ink.clear();
          expect(ink.enabled, isFalse);
          expect(metadata()['ink_layer'], 'unsupported');
          expect(metadata()['predictor'], 'core');
          ink.dispose();
        }
        expect(calls, isEmpty);
      });
    });
  }
}
