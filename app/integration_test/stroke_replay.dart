import 'dart:math' as math;
import 'dart:ui';

List<Offset> replayStroke(int seed, Rect bounds, int stroke) {
  final random = math.Random(seed + stroke);
  final cell = stroke * 17 % 30;
  var point = Offset(
    bounds.left + (cell % 6 + random.nextDouble()) / 6 * bounds.width,
    bounds.top + (cell ~/ 6 + random.nextDouble()) / 5 * bounds.height);
  final count = stroke == 29 ? 10000 : 40 + random.nextInt(81);
  var angle = random.nextDouble() * 2 * math.pi;
  return List.generate(count, (i) {
    if (i == 0 || i % 19 >= 16) return point;
    angle += i % 13 == 0
      ? (random.nextBool() ? 1 : -1) * math.pi * (0.5 + random.nextDouble() * 0.5)
      : (random.nextDouble() - 0.5) * 0.35;
    final step = 3 + random.nextDouble() * 3;
    var dx = math.cos(angle) * step;
    var dy = math.sin(angle) * step;
    if (point.dx + dx < bounds.left || point.dx + dx > bounds.right) {
      dx = -dx;
      angle = math.pi - angle;
    }
    if (point.dy + dy < bounds.top || point.dy + dy > bounds.bottom) {
      dy = -dy;
      angle = -angle;
    }
    point += Offset(dx, dy);
    return point;
  });
}
