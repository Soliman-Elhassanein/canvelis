import 'dart:math' as math;
import 'dart:ui' show Offset, RRect, Rect;

const visualBlue = 0x1848ceff;
const visualRed = 0xce4818ff;
const _tolerance = 12;
const _visibleDelta = 100 + 2 * _tolerance;

typedef VisualChecks = Map<(int, int), (int, int)>;
typedef VisualPixel = int Function(int x, int y);
typedef VisualCard = (int, RRect);

String visualCardBounds(List<VisualCard> cards) => [
  for (final (id, box) in cards) '$id=[${box.left},${box.top},${box.right},${box.bottom}] radius=${box.tlRadiusX}',
].join(', ');

List<VisualCard> cardsAboveVisual(List<VisualCard> stack, int id) {
  final index = stack.indexWhere((card) => card.$1 == id);
  if (index < 0) throw StateError('missing visual $id in stack ${visualCardBounds(stack)}');
  final bounds = stack[index].$2.outerRect;
  return [for (final card in stack.skip(index + 1)) if (card.$2.outerRect.overlaps(bounds)) card];
}

VisualCard? _cover(List<VisualCard> cards, int x, int y) {
  if (cards.isEmpty) return null;
  final point = Offset(x + 0.5, y + 0.5);
  for (final card in cards.reversed) {
    if (card.$2.contains(point)) return card;
  }
  return null;
}

void requireClearSample(List<VisualCard> above, int x, int y) {
  final cover = _cover(above, x, y);
  if (cover != null) throw StateError('card ${visualCardBounds([cover])} covers visual sample ($x,$y)');
}

bool _intersects(List<VisualCard> cards, int x, int y, double size) {
  if (cards.isEmpty) return false;
  final footprint = Rect.fromLTWH(x.toDouble(), y.toDouble(), size, size);
  return cards.any((card) => card.$2.outerRect.overlaps(footprint));
}

int _gap(int a, int b) {
  var gap = 0;
  for (final shift in const [8, 16, 24]) {
    gap = math.max(gap, (((a >> shift) & 255) - ((b >> shift) & 255)).abs());
  }
  return gap;
}

bool matchesVisual(int actual, int expected) =>
    (actual & 255) == 255 && (expected & 255) == 255 && _gap(actual, expected) <= _tolerance;

bool needsInkControl(VisualChecks checks) => !checks.values.any((pair) =>
    _gap(pair.$1, visualBlue) > 2 * _tolerance && _gap(pair.$2, visualRed) > 2 * _tolerance);

void addInkControl(VisualChecks checks, Rect area, VisualPixel ink, {List<VisualCard> cards = const []}) {
  for (var y = area.top.ceil(); y < area.bottom.floor(); y++) {
    for (var x = area.left.ceil(); x < area.right.floor(); x++) {
      final pixel = ink(x, y);
      if ((pixel & 255) != 255 || checks.containsKey((x, y)) || _intersects(cards, x, y, 1)) continue;
      checks[(x, y)] = (pixel, pixel);
      return;
    }
  }
  throw StateError('no opaque foreground ink in the reference control area $area cards=${visualCardBounds(cards)}');
}

VisualChecks visualChecks(Rect rect, VisualPixel blue, VisualPixel red,
    {List<VisualCard> above = const [], double shadowReach = 0}) {
  final checks = <(int, int), (int, int)>{};
  void add(int x, int y) => checks[(x, y)] = (blue(x, y), red(x, y));
  const offsets = [-0.2, 0.0, 0.2];
  for (final dx in offsets) {
    for (final dy in offsets) {
      final x = (rect.center.dx + rect.width * dx).floor(), y = (rect.center.dy + rect.height * dy).floor();
      requireClearSample(above, x, y);
      add(x, y);
    }
  }
  if (checks.length != 9) throw StateError('visual samples overlap');

  final interior = rect.deflate(rect.shortestSide * 0.15);
  final shadows = [for (final (id, card) in above) (id, card.inflate(shadowReach))];
  var visible = false;
  var strongest = 0;
  var ink = (0, 0);
  for (var y = interior.top.ceil(); y < interior.bottom.floor(); y++) {
    for (var x = interior.left.ceil(); x < interior.right.floor(); x++) {
      if (_intersects(above, x, y, 1)) continue;
      final a = blue(x, y), b = red(x, y);
      final contrast = math.min(_gap(a, visualBlue), _gap(b, visualRed));
      if (contrast > strongest) {
        strongest = contrast;
        ink = (x, y);
      }
      if (visible || x + 3 > interior.right || y + 3 > interior.bottom || _intersects(shadows, x, y, 3)) continue;
      var changes = true;
      for (var i = x; i < x + 3 && changes; i++) {
        for (var j = y; j < y + 3; j++) {
          final before = blue(i, j), after = red(i, j);
          if ((after >> 24) - (before >> 24) <= _visibleDelta ||
              ((before >> 8) & 255) - ((after >> 8) & 255) <= _visibleDelta) {
            changes = false;
            break;
          }
        }
      }
      if (!changes) continue;
      visible = true;
      for (var i = x; i < x + 3; i++) {
        for (var j = y; j < y + 3; j++) {
          add(i, j);
        }
      }
    }
  }
  if (!visible) {
    throw StateError('no visible 3x3 blue-to-red area in the reference, above=${visualCardBounds(above)} shadowReach=$shadowReach');
  }
  if (strongest > 0) add(ink.$1, ink.$2);
  return checks;
}

String? visualMismatch(VisualChecks checks, VisualPixel shown, {required bool red}) {
  for (final entry in checks.entries) {
    final (x, y) = entry.key;
    final expected = red ? entry.value.$2 : entry.value.$1;
    final actual = shown(x, y);
    if (!matchesVisual(actual, expected)) {
      return '($x,$y) RGBA expected 0x${expected.toRadixString(16)} got 0x${actual.toRadixString(16)}';
    }
  }
  return null;
}
