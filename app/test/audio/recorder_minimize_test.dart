import 'dart:async';
import 'dart:io';

import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart' show loadExternalLibrary;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' show ExternalLibraryLoaderConfig;
import 'package:flutter_test/flutter_test.dart';

import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';

void main() {
  setUpAll(() async {
    const recorderTest = bool.fromEnvironment('RECORDER_TEST');
    const library = ExternalLibraryLoaderConfig(stem: 'canvelis_core', ioDirectory: 'rust/target/recorder/release/', webPrefix: null);
    await RustLib.init(externalLibrary: recorderTest ? await loadExternalLibrary(library) : null);
    if (recorderTest) expect(core.silentAudio(), isTrue);
    await loadTextFonts();
  });

  testWidgets('Select misses the minimized recorder and Show restores it at its pinned position', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true, selectMode: core.SelectMode.rectangle));
    await tapDockTool(tester, 'Select');
    await frames(tester);
    final id = core.addRecorder()!;
    core.pan(dx: -110, dy: 72);
    coreChanged(tester);
    await frames(tester);
    final box = find.byKey(ValueKey('pinned-recorder-$id'));
    final start = tester.getRect(box);
    final area = start.inflate(32);
    await pillAction(tester, id, 'Minimize to Embeds');
    expect(box, findsNothing);
    expect(pillOf(id), findsNothing);
    expect(core.selectionCount(), 0);
    await press(tester, start.center);
    expect(core.selectionCount(), 0);
    await press(tester, area.topLeft, to: area.bottomRight);
    expect(core.selectionCount(), 0);

    await tester.tap(find.byTooltip('Embeds'));
    await frames(tester);
    final item = core.listEmbeds().single;
    expect(item.id, id);
    expect(item.floating, isFalse);
    expect(item.state, core.FloatingState.minimized);
    final row = find.byKey(ValueKey('embed-list-row-$id'));
    await tester.tap(find.descendant(of: row, matching: find.byTooltip('Show ${item.name}')));
    await frames(tester);
    expect(tester.getRect(box), start);
    await tester.tap(find.byTooltip('Close embeds'));
    await frames(tester);
    await press(tester, area.topLeft, to: area.bottomRight);
    expect(core.selectionCount(), 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Hide during permission hands Stop back to the restored recorder and the take survives reopen', (tester) async {
    if (!Platform.isLinux || !core.silentAudio()) {
      markTestSkipped('Requires Linux and the silent-audio test library');
      return;
    }
    const timeout = Duration(seconds: 5);
    final folder = Directory.systemTemp.createTempSync('recorder-minimize-');
    addTearDown(() => folder.deleteSync(recursive: true));
    addTearDown(() => core.stopAudio().timeout(timeout));
    final messenger = tester.binding.defaultBinaryMessenger;
    const microphone = MethodChannel('canvelis/microphone');
    final requested = Completer<void>();
    final permission = Completer<bool>();
    messenger.setMockMethodCallHandler(microphone, (call) async {
      expect(call.method, 'request');
      requested.complete();
      return permission.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(microphone, null));
    await openCanvas(tester, settings: DeviceSettings(canvasFolder: folder.path, microphoneAllowed: true, penPopupShown: true));
    final id = core.addRecorder()!;
    coreChanged(tester);
    await frames(tester);
    await tester.tap(find.byKey(ValueKey('recorder-record-$id')));
    await pumpUntil(tester, () => requested.isCompleted, waitingFor: 'microphone permission request');
    final title = core.listEmbeds().single.name;
    await tester.tap(find.byTooltip('Embeds'));
    await frames(tester);
    await tester.tap(find.byTooltip('Hide $title'));
    await frames(tester);
    final box = find.byKey(ValueKey('pinned-recorder-$id'));
    expect(box, findsNothing);
    expect(core.audioState().mode, core.AudioMode.asking);
    permission.complete(true);
    final stop = find.byKey(const ValueKey('recorder-stop-away'));
    await pumpUntilFound(tester, stop.hitTestable());
    await pumpUntil(tester, () => core.audioState().samples > BigInt.zero, waitingFor: 'audio capture');
    expect(core.audioState().mode, core.AudioMode.recording);
    expect(box, findsNothing);
    await tester.tap(find.byTooltip('Show $title'));
    await frames(tester);
    expect(stop, findsNothing);
    expect(core.audioState().mode, core.AudioMode.recording);
    final inlineStop = find.byKey(ValueKey('recorder-stop-$id'));
    await tester.tap(inlineStop.hitTestable());
    await pumpUntil(tester, () => (core.recorderSound(id: id)?.$2 ?? BigInt.zero) > BigInt.zero, waitingFor: 'saved recording');
    expect(core.audioState().mode, core.AudioMode.idle);
    await frames(tester);
    expect(inlineStop, findsNothing);
    final (name, samples) = core.recorderSound(id: id)!;
    expect(await tester.runAsync(() => core.soundSamples(path: '${folder.path}/Sounds/$name').timeout(timeout)), samples);
    await tester.pumpWidget(const SizedBox.shrink());
    final canvasId = List.filled(16, 8);
    final bytes = await tester.runAsync(() => core.saveDocument(canvasId: canvasId).timeout(timeout));
    core.newCanvas();
    expect(await tester.runAsync(() => core.openDocument(bytes: bytes!).timeout(timeout)), canvasId);
    expect(core.recorderSound(id: id), (name, samples));
  });
}
