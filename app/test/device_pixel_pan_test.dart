import 'package:canvelis/input.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('pan steps land on whole device pixels and never drift from the requested pan', () {
    for (final ratio in [1.0, 1.25, 2.0, 2.625]) {
      final steps = DevicePixelPan();
      var wanted = (0.0, 0.0);
      var applied = (0.0, 0.0);
      for (var i = 0; i < 500; i++) {
        final dx = (i % 7 - 3) * 0.37 + 0.11;
        final dy = (i % 5 - 2) * 1.13 - 0.07;
        final (x, y) = steps.take(dx, dy, ratio);
        for (final device in [x * ratio, y * ratio]) {
          expect((device - device.roundToDouble()).abs(), lessThan(1e-9), reason: '$ratio: step $i is $device device px');
        }
        wanted = (wanted.$1 + dx, wanted.$2 + dy);
        applied = (applied.$1 + x, applied.$2 + y);
        expect((wanted.$1 - applied.$1).abs() * ratio, lessThanOrEqualTo(0.5 + 1e-9), reason: '$ratio: x drift at $i');
        expect((wanted.$2 - applied.$2).abs() * ratio, lessThanOrEqualTo(0.5 + 1e-9), reason: '$ratio: y drift at $i');
      }
    }
  });

  test('whole device pixel pans pass through unchanged', () {
    final steps = DevicePixelPan();
    expect(steps.take(3, -2, 1), (3.0, -2.0));
    expect(steps.take(1.5, 0.5, 2), (1.5, 0.5));
  });

  test('a carried half pixel does not make vertical pans jitter sideways', () {
    final steps = DevicePixelPan();
    expect(steps.take(0.5, 0, 1).$1, 1.0);
    final sideways = [for (var i = 0; i < 6; i++) steps.take(0, 1, 1).$1];
    expect(sideways, everyElement(0.0));
    final back = DevicePixelPan()..take(-0.5, 0, 1);
    expect([for (var i = 0; i < 6; i++) back.take(0, 1, 1).$1], everyElement(0.0));
  });

  test('the remainder is dropped when the pixel ratio or the camera changes under it', () {
    final steps = DevicePixelPan();
    expect(steps.take(0.4, 0, 1, camera: 1).$1, 0.0);
    steps.moved(1);
    expect(steps.take(0.4, 0, 1, camera: 1).$1, 1.0, reason: 'the same camera keeps the remainder');
    steps.moved(2);
    expect(steps.take(0.4, 0, 1, camera: 2).$1, 0.0);
    steps.moved(2);
    expect(steps.take(0.4, 0, 1, camera: 3).$1, 0.0, reason: 'a zoom or reset elsewhere drops the remainder');
    steps.moved(3);
    expect(steps.take(0.4, 0, 1, camera: 3).$1, 1.0);
    steps.moved(3);
    expect(steps.take(0.3, 0, 1, camera: 3).$1, 0.0);
    steps.moved(3);
    expect(steps.take(0.2, 0, 2, camera: 3).$1, 0.0, reason: 'a new pixel ratio drops the old device remainder');
  });
}
