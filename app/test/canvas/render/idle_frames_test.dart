import 'dart:io';

import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/embeds/image_intake.dart';
import 'package:canvelis/ink_layer.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_toast.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/analytic_presenter.dart';
import '../../support/fake_engine.dart';

const _image = 'test/fixtures/embeds/clean/opaque.png';
const _paper = Offset(700, 450);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late RunRecords records;
  late ValueNotifier<bool> shown;
  late EmbedImages images;
  late ValueNotifier<Offset> place;

  setUp(() {
    shown = ValueNotifier(true);
    place = ValueNotifier(Offset.zero);
  });

  Widget app({Widget? over}) => MaterialApp(
    theme: CanvelisTheme.light(),
    home: Stack(children: [
      ListenableBuilder(listenable: Listenable.merge([shown, place]), builder: (context, child) => TickerMode(
        enabled: shown.value,
        child: Transform.translate(offset: place.value, child: child),
      ), child: CanvasScreen(
        inkLayer: false,
        records: records,
        presenter: (cache) {
          images = cache;
          return AnalyticPresenter();
        },
        settings: const DeviceSettings(penPopupShown: true, penPrediction: true, defaultToolPosition: ToolPosition.left,
            seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
        onUpdateSettings: (next) async => next,
      )),
      ?over,
    ]),
  );

  Future<void> rest(WidgetTester tester) async {
    for (var i = 0; i < 200 && tester.binding.hasScheduledFrame; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.binding.hasScheduledFrame, isFalse, reason: 'the canvas keeps asking for frames');
  }

  Future<void> open(WidgetTester tester, {int strokes = 0}) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(InkLayer.channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(InkLayer.channel, null));
    messenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async => call.method == 'Clipboard.hasStrings' ? {'value': false} : null);
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    records = RunRecords(recordFrameMemory: false);
    core.loadScene(seed: BigInt.zero, strokes: strokes);
    await tester.pumpWidget(app());
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 2));
    await rest(tester);
  }

  Future<void> wakes(WidgetTester tester, String what, Future<void> Function() act) async {
    await rest(tester);
    final before = records.totalFrames;
    await act();
    expect(tester.binding.hasScheduledFrame, isTrue, reason: '$what asks for a frame');
    await tester.pump();
    expect(records.totalFrames, greaterThan(before), reason: '$what redraws the canvas');
  }

  Future<void> pickImage(WidgetTester tester, String path) async {
    const channel = MethodChannel('plugins.flutter.io/file_selector');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => [path]);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Add image'));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  for (final (name, strokes) in [('an empty canvas', 0), ('a canvas with many strokes', 400)]) {
    testWidgets('$name at rest schedules no frames', (tester) async {
      await open(tester, strokes: strokes);
      final frames = records.totalFrames;
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(seconds: 1));
        expect(tester.binding.hasScheduledFrame, isFalse);
      }
      expect(records.totalFrames, frames);
    });
  }

  testWidgets('a picture wakes the canvas when it is decoded', (tester) async {
    await open(tester);
    final ticket = core.beginAddImages();
    final intake = await tester.runAsync(() async => core.intakeBytes(
        bytes: File(_image).readAsBytesSync(), budgetLeft: core.addBudget(ticket: ticket)));
    core.addImages(ticket: ticket, items: [intake!.item!]);
    final asset = core.listEmbeds().single.assetId;
    await tester.sendEventToBinding(TestPointer(1, PointerDeviceKind.mouse).hover(_paper));
    await tester.pump(const Duration(seconds: 3));
    expect(images.lookup(asset, 12, 1), isNull);
    await wakes(tester, 'the decoded picture', () =>
        tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300))));
    expect(images.lookup(asset, 12, 1), isNotNull);
    await rest(tester);
  });

  testWidgets('adding a picture ends with the canvas at rest', (tester) async {
    await open(tester);
    await pickImage(tester, _image);
    expect(core.listEmbeds(), hasLength(1));
    await tester.pump(const Duration(seconds: 2));
    await rest(tester);
    final frames = records.totalFrames;
    await tester.pump(const Duration(minutes: 1));
    expect(tester.binding.hasScheduledFrame, isFalse);
    expect(records.totalFrames, frames);
  });

  for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
    testWidgets('${kind.name} input wakes the canvas on every event and leaves it at rest', (tester) async {
      await open(tester);
      late TestGesture gesture;
      await wakes(tester, 'down', () async => gesture = await tester.startGesture(_paper, kind: kind));
      await wakes(tester, 'move', () => gesture.moveBy(const Offset(60, 20)));
      await wakes(tester, 'up', () => gesture.up());
      await tester.pump(const Duration(seconds: 2));
      await rest(tester);
    });
  }

  for (final (name, point) in <(String, Future<void> Function(WidgetTester))>[
    ('a pen tap', (tester) => tester.tapAt(_paper, kind: PointerDeviceKind.stylus)),
    ('a mouse moving over', (tester) => tester.sendEventToBinding(TestPointer(3, PointerDeviceKind.mouse).hover(_paper))),
    ('a pen hovering', (tester) => tester.sendEventToBinding(TestPointer(4, PointerDeviceKind.stylus).hover(_paper))),
    ('the wheel', (tester) => tester.sendEventToBinding(
        (TestPointer(5, PointerDeviceKind.mouse)..hover(_paper)).scroll(const Offset(0, 40)))),
    ('the touchpad', (tester) => tester.sendEventToBinding(
        TestPointer(6, PointerDeviceKind.trackpad).panZoomStart(_paper))),
  ]) {
    testWidgets('$name keeps frames coming for two seconds, then the canvas rests', (tester) async {
      await open(tester);
      await wakes(tester, name, () => point(tester));
      for (var ms = 0; ms < 1950; ms += 50) {
        final before = records.totalFrames;
        await tester.pump(const Duration(milliseconds: 50));
        expect(records.totalFrames, before + 1, reason: 'a frame ${ms + 50} ms after the last event');
        expect(tester.binding.hasScheduledFrame, isTrue, reason: 'and the next one is asked for');
      }
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.binding.hasScheduledFrame, isFalse, reason: 'the canvas rests after two seconds');
    });
  }

  testWidgets('a cancelled touch and the wheel wake the canvas', (tester) async {
    await open(tester);
    final gesture = await tester.startGesture(_paper, kind: PointerDeviceKind.touch);
    await wakes(tester, 'cancel', () => gesture.cancel());
    final before = core.navigationRevision();
    final mouse = TestPointer(9, PointerDeviceKind.mouse)..hover(_paper);
    await wakes(tester, 'wheel', () => tester.sendEventToBinding(mouse.scroll(const Offset(0, 40))));
    expect(core.navigationRevision(), isNot(before));
  });

  testWidgets('undo from the keyboard wakes the canvas', (tester) async {
    await open(tester);
    await tester.dragFrom(_paper, const Offset(90, 30), kind: PointerDeviceKind.mouse);
    await rest(tester);
    expect(core.canUndo(), isTrue);
    await wakes(tester, 'undo', () async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    });
    expect(core.canUndo(), isFalse);
  });

  testWidgets('a window resize and coming back to the app wake the canvas', (tester) async {
    await open(tester);
    await wakes(tester, 'resize', () async => tester.view.physicalSize = const Size(900, 700));
    expect(tester.binding.hasScheduledFrame, isTrue, reason: 'one more frame places what is measured from the last one');
    await rest(tester);
    void go(List<AppLifecycleState> states) => states.forEach(tester.binding.handleAppLifecycleStateChanged);
    go([AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
    await wakes(tester, 'coming back', () async =>
        go([AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]));
  });

  for (final (name, act) in <(String, Future<void> Function(WidgetTester))>[
    ('switching away', (tester) async =>
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive)),
    ('asking for the previous view when there is none', (tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    }),
  ]) {
    testWidgets('$name finishes a selection held still, and shows it', (tester) async {
      await open(tester, strokes: 3);
      core.setTool(tool: core.Tool.select);
      final mouse = await tester.startGesture(const Offset(400, 200), kind: PointerDeviceKind.mouse);
      await mouse.moveBy(const Offset(300, 300));
      await wakes(tester, name, () => act(tester));
      await mouse.up();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await rest(tester);
    });
  }

  testWidgets('a canvas behind another screen rests, and wakes when it is shown again', (tester) async {
    await open(tester);
    shown.value = false;
    await rest(tester);
    final before = records.totalFrames;
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(records.totalFrames, before);
    await wakes(tester, 'showing it', () async => shown.value = true);
    expect(tester.binding.hasScheduledFrame, isTrue, reason: 'one more frame places what is measured from the last one');
    await rest(tester);
    shown.value = false;
    await rest(tester);
    await tester.tapAt(_paper);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse, reason: 'a tap on the other screen does not keep the canvas awake');
  });

  testWidgets('a canvas that stops on whole pixels is drawn once more, sharp', (tester) async {
    await open(tester);
    Future<void> moveTo(Offset to) async {
      place.value = to;
      await tester.pump();
    }

    await wakes(tester, 'leaving whole pixels', () => moveTo(const Offset(0.5, 0)));
    await rest(tester);
    final frames = records.totalFrames;
    await moveTo(const Offset(0.25, 0));
    await rest(tester);
    expect(records.totalFrames, frames, reason: 'a canvas that only slides is not drawn again');
    await wakes(tester, 'stopping', () => moveTo(Offset.zero));
    await rest(tester);
  });

  test('adding images reports when it is over, so files can be dropped again', () async {
    final busy = <bool>[];
    late final ImageIntake intake;
    intake = ImageIntake(
      controller: CanvasController(FakeEngine()),
      alive: () => true,
      toast: (_, {actionLabel, onAction, duration, progress = false}) {},
      announce: (_) {},
      imageCount: () => 0,
      hideProgress: () {},
      added: (_) {},
      pasteText: (_, _) {},
      pastedHere: (prepare: () {}, done: () {}),
      busyChanged: () => busy.add(intake.busy),
    );
    await intake.run((_) async => busy.add(intake.busy));
    expect(busy, [true, false]);
  });

  testWidgets('an animation over the canvas does not redraw it', (tester) async {
    await open(tester);
    await tester.pumpWidget(app(over: const CircularProgressIndicator()));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final before = records.totalFrames;
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.binding.hasScheduledFrame, isTrue, reason: 'the spinner still turns');
    }
    expect(records.totalFrames, before);
    await tester.tapAt(_paper, kind: PointerDeviceKind.stylus);
    await tester.pump();
    expect(records.totalFrames, greaterThan(before), reason: 'the pen still draws at once');
    await tester.pumpWidget(app());
    await rest(tester);
  });

  testWidgets('a message wakes the canvas when it shows and when its time is up', (tester) async {
    await open(tester);
    final folder = Directory.systemTemp.createTempSync('canvelis-idle-');
    addTearDown(() => folder.deleteSync(recursive: true));
    await pickImage(tester, (File('${folder.path}/bad.png')..writeAsStringSync('not a picture')).path);
    expect(find.byType(CanvasToast), findsOneWidget);
    await rest(tester);
    await tester.pump(const Duration(seconds: 30));
    for (var i = 0; i < 60 && tester.binding.hasScheduledFrame; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(CanvasToast), findsNothing);
    await rest(tester);
  });

  testWidgets('a long pause mid-stroke does not stretch the predicted pen tip', (tester) async {
    tester.view.display.refreshRate = 0;
    addTearDown(tester.view.display.reset);
    await open(tester);
    final pen = await tester.startGesture(_paper, kind: PointerDeviceKind.stylus);
    Future<void> move(int i) async {
      await pen.moveBy(Offset(4, i.isEven ? 12 : -12), timeStamp: Duration(milliseconds: 8 * i));
      await tester.pump(const Duration(milliseconds: 8));
    }
    for (var i = 1; i <= 12; i++) {
      await move(i);
    }
    await rest(tester);
    await tester.pump(const Duration(minutes: 1));
    await move(13);
    final frame = records.lines.lastWhere((line) => line['kind'] == 'frame');
    expect(frame['tip_x'], isNot(frame['last_x']), reason: 'the tip is predicted');
    expect((frame['tip_x']! as double) - (frame['last_x']! as double), lessThan(20));
    await pen.up();
    await rest(tester);
  });
}
