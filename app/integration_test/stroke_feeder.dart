import 'package:canvelis/src/rust/api.dart' as core;

class StrokeFeeder {
  StrokeFeeder(int seed) : _next = seed * 10000, _timeUs = seed * 1000000;

  int _next;
  int _timeUs;

  void draw(List<(double, double, double)> points) {
    final id = BigInt.from(++_next);
    final (x, y, pressure) = points.first;
    core.pointerDown(id: id, x: x, y: y, pressure: pressure, tUs: BigInt.from(_timeUs += 50000));
    for (final (x, y, pressure) in points.skip(1)) {
      core.pointerMove(id: id, x: x, y: y, pressure: pressure, tUs: BigInt.from(_timeUs += 4000));
    }
    core.pointerUp(id: id, tUs: BigInt.from(_timeUs += 4000));
  }
}
