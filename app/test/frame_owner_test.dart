import 'dart:async';

import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Canvas extends StatefulWidget {
  const _Canvas({super.key, this.duringBuild, this.everyFrame});

  final void Function(FrameOwner frames)? duringBuild;
  final VoidCallback? everyFrame;

  @override
  State<_Canvas> createState() => _CanvasState();
}

class _CanvasState extends State<_Canvas> {
  late final frames = FrameOwner(redraw: () => setState(() {}), everyFrame: widget.everyFrame);
  final drawn = <Set<FrameReason>>[];

  @override
  void initState() {
    super.initState();
    frames.open();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    frames.shown = TickerMode.valuesOf(context).enabled;
  }

  @override
  void dispose() {
    frames.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    drawn.add(frames.take());
    widget.duringBuild?.call(frames);
    return const SizedBox();
  }
}

void main() {
  const tick = Duration(milliseconds: 16);
  late GlobalKey<_CanvasState> key;
  _CanvasState canvas() => key.currentState!;
  FrameOwner frames() => canvas().frames;
  List<Set<FrameReason>> drawn() => canvas().drawn;

  Future<void> rest(WidgetTester tester) async {
    for (var i = 0; i < 200 && tester.binding.hasScheduledFrame; i++) {
      await tester.pump(tick);
    }
    expect(tester.binding.hasScheduledFrame, isFalse);
  }

  Future<void> open(WidgetTester tester, {void Function(FrameOwner frames)? duringBuild, VoidCallback? everyFrame}) async {
    key = GlobalKey();
    await tester.pumpWidget(_Canvas(key: key, duringBuild: duringBuild, everyFrame: everyFrame));
    await rest(tester);
    drawn().clear();
  }

  testWidgets('many changes make one frame that knows them all, and one more to measure', (tester) async {
    await open(tester);
    final before = frames().drawnFrames;
    frames()
      ..changed(FrameReason.ink)
      ..changed(FrameReason.ink)
      ..changed(FrameReason.texture);
    await rest(tester);
    expect(drawn(), [{FrameReason.ink, FrameReason.texture}, {FrameReason.measured}]);
    expect(frames().drawnFrames, before + 2);
    expect(frames().counts[FrameReason.ink], 1);
    expect(frames().last, {FrameReason.measured});
  });

  testWidgets('frames that something else asks for do not redraw the canvas', (tester) async {
    await open(tester);
    for (var i = 0; i < 10; i++) {
      tester.binding.scheduleFrame();
      await tester.pump(tick);
    }
    expect(drawn(), isEmpty);
  });

  testWidgets('a change while a frame is built gets the next frame', (tester) async {
    var left = 1;
    await open(tester, duringBuild: (frames) {
      if (left-- > 0) frames.changed(FrameReason.image);
    });
    left = 1;
    frames().changed(FrameReason.view);
    await rest(tester);
    expect(drawn(), [{FrameReason.view}, {FrameReason.image}, {FrameReason.measured}]);
  });

  testWidgets('a change after a frame is built, but before it is over, gets the next frame', (tester) async {
    await open(tester);
    frames().changed(FrameReason.view);
    SchedulerBinding.instance.addPostFrameCallback((_) => frames().changed(FrameReason.window));
    await rest(tester);
    expect(drawn(), [{FrameReason.view}, {FrameReason.window}, {FrameReason.measured}]);
  });

  testWidgets('a change made as a frame begins is in that frame', (tester) async {
    await open(tester);
    SchedulerBinding.instance.scheduleFrameCallback((_) => frames().changed(FrameReason.view));
    await tester.pump(tick);
    expect(drawn(), [{FrameReason.view}]);
    SchedulerBinding.instance.scheduleFrameCallback((_) => scheduleMicrotask(() => frames().changed(FrameReason.ink)));
    await tester.pump(tick);
    expect(drawn().last, contains(FrameReason.ink));
  });

  testWidgets('a hidden canvas asks for nothing and shows what changed once it is back', (tester) async {
    key = GlobalKey();
    Widget app({required bool shown}) => TickerMode(enabled: shown, child: _Canvas(key: key));
    await tester.pumpWidget(app(shown: true));
    await rest(tester);
    await tester.pumpWidget(app(shown: false));
    await rest(tester);
    drawn().clear();
    frames()
      ..pointed()
      ..changed(FrameReason.texture);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pumpWidget(app(shown: true));
    await rest(tester);
    expect(drawn().first, {FrameReason.texture});
  });

  testWidgets('a hidden window loses no change', (tester) async {
    await open(tester);
    void go(List<AppLifecycleState> states) => states.forEach(tester.binding.handleAppLifecycleStateChanged);
    go([AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
    frames().changed(FrameReason.texture);
    expect(tester.binding.hasScheduledFrame, isFalse);
    go([AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await rest(tester);
    expect(drawn().first, contains(FrameReason.texture));
  });

  testWidgets('the pointer keeps frames coming for two seconds', (tester) async {
    await open(tester);
    frames().pointed();
    await tester.pump(tick);
    await tester.pump(tick);
    for (var ms = 32; ms < 1950; ms += 50) {
      final before = drawn().length;
      await tester.pump(const Duration(milliseconds: 50));
      expect(drawn(), hasLength(before + 1));
      expect(drawn().last, {FrameReason.awake});
      expect(frames().intervalUs, ms == 32 ? anything : 50000);
    }
    await rest(tester);
  });

  testWidgets('a closed canvas asks for nothing and leaves nobody waiting', (tester) async {
    await open(tester);
    final closed = frames();
    var over = 0;
    unawaited(closed.drawn.then((_) => over++));
    await tester.pumpWidget(const SizedBox());
    await rest(tester);
    closed
      ..changed(FrameReason.texture)
      ..pointed();
    unawaited(closed.drawn.then((_) => over++));
    await tester.pump();
    expect(over, 2);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('waiting for the next canvas frame asks for none', (tester) async {
    await open(tester);
    var over = false;
    unawaited(frames().drawn.then((_) => over = true));
    expect(tester.binding.hasScheduledFrame, isFalse);
    tester.binding.scheduleFrame();
    await tester.pump(tick);
    expect(over, isFalse);
    frames().changed(FrameReason.selection);
    await tester.pump(tick);
    expect(over, isTrue);
  });

  testWidgets('what is measured is looked at after every frame, and may ask for one', (tester) async {
    var looks = 0;
    await open(tester, everyFrame: () {
      if (++looks == 5) frames().changed(FrameReason.window);
    });
    expect(looks, greaterThan(0));
    looks = 0;
    for (var i = 0; i < 5; i++) {
      tester.binding.scheduleFrame();
      await tester.pump(tick);
    }
    expect(looks, 5);
    expect(drawn(), isEmpty);
    await tester.pump(tick);
    expect(drawn(), [{FrameReason.window}]);
  });
}
