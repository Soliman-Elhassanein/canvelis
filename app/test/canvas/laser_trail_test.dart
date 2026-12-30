import 'package:canvelis/canvas_screen/laser.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const start = Offset(30, 40);
  const end = Offset(160, 90);
  const lifetime = Duration(milliseconds: 320);
  late LaserTrail trail;

  Future<void> mount(WidgetTester tester) async {
    trail = LaserTrail();
    addTearDown(trail.dispose);
    await tester.pumpWidget(LaserOverlay(trail: trail));
  }

  Finder paint() => find.descendant(of: find.byType(LaserOverlay), matching: find.byType(CustomPaint));

  testWidgets('a tap fades through the last millisecond and then stops', (tester) async {
    await mount(tester);
    expect(paint(), paintsNothing);
    trail.start(start);
    trail.release();
    await tester.pump();
    expect(paint(), paints..circle(x: 30, y: 40, color: const Color(0x44FF1639)));
    await tester.pump(const Duration(milliseconds: 160));
    expect(paint(), paints..circle(x: 30, y: 40, color: const Color(0x22FF1639)));
    trail.release();
    await tester.pump(const Duration(milliseconds: 159));
    expect(paint(), paints..circle(x: 30, y: 40));
    await tester.pump(const Duration(milliseconds: 1));
    expect(paint(), paintsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a drag leaves a fading tail and a stationary bright head without frames', (tester) async {
    await mount(tester);
    trail.start(start);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
    trail.move(end);
    await tester.pump();
    expect(paint(), paints..something((method, args) {
      if (method != #drawPath) return false;
      final paint = args[1] as Paint;
      final metric = (args.first as Path).computeMetrics().single;
      return paint.strokeCap == StrokeCap.round && paint.strokeJoin == StrokeJoin.round &&
          metric.getTangentForOffset(0)!.position == start;
    }));
    await tester.pump(lifetime);
    expect(paint(), paints..circle(x: 160, y: 90, color: const Color(0x44FF1639)));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pump(const Duration(seconds: 10));
    expect(paint(), paints..circle(x: 160, y: 90, color: const Color(0x44FF1639)));
    trail.release();
    await tester.pump();
    await tester.pump(lifetime);
    expect(paint(), paintsNothing);
  });

  testWidgets('release during motion keeps the original tail expiry', (tester) async {
    await mount(tester);
    trail.start(start);
    trail.move(end);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));
    trail.release();
    trail.move(start);
    await tester.pump(const Duration(milliseconds: 160));
    expect(paint(), paints..circle(x: 160, y: 90, color: const Color(0x22FF1639)));
    await tester.pump(const Duration(milliseconds: 160));
    expect(paint(), paintsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a fresh press replaces a fading stroke and cancellation ignores late input', (tester) async {
    await mount(tester);
    trail.start(start);
    for (var i = 1; i <= 1000; i++) {
      trail.move(Offset(i.toDouble(), 40));
    }
    await tester.pump();
    expect(paint(), paints..something((method, args) {
      if (method != #drawPath) return false;
      final paint = args[1] as Paint;
      final metric = (args.first as Path).computeMetrics().single;
      return paint.strokeCap == StrokeCap.round && paint.strokeJoin == StrokeJoin.round &&
          metric.getTangentForOffset(0)!.position == const Offset(904, 40) &&
          metric.getTangentForOffset(1)!.position == const Offset(905, 40);
    }));
    trail.release();
    await tester.pump(const Duration(milliseconds: 100));
    trail.start(end);
    await tester.pump();
    expect(paint(), paints..circle(x: 160, y: 90));
    expect(tester.binding.hasScheduledFrame, isFalse);
    trail.move(start);
    trail.clear();
    trail.move(end);
    trail.release();
    await tester.pump();
    expect(paint(), paintsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('the overlay passes taps through and unmounting stops animation', (tester) async {
    await mount(tester);
    var taps = 0;
    await tester.pumpWidget(Stack(textDirection: TextDirection.ltr, fit: StackFit.expand, children: [
      GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => taps++),
      LaserOverlay(trail: trail),
    ]));
    trail.start(start);
    await tester.pump();
    await tester.tapAt(start);
    expect(taps, 1);
    trail.release();
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a fast diagonal and tight turn use a connected laser path', (tester) async {
    await mount(tester);
    trail
      ..start(start)
      ..move(const Offset(300, 210))
      ..move(const Offset(295, 200));
    await tester.pump();
    expect(paint(), paints..path(style: PaintingStyle.stroke)..circle(x: 295, y: 200));
  });
}
