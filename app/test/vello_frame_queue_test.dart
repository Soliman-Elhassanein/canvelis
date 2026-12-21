import 'dart:async';

import 'package:canvelis/canvas/render/vello_frame_queue.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('publishes completed motion and coalesces only waiting work', () async {
    final started = <int, Completer<int?>>{};
    final shown = <int>[];
    final released = <int>[];
    final queue = VelloFrameQueue<int, int>(
      (key) => (started[key] = Completer<int?>()).future,
      publish: (_, result) => shown.add(result),
      releaseRequest: (_) {},
      releaseResult: released.add,
      equivalent: (a, b) => a == b,
    );

    queue.submit(1);
    queue.submit(2);
    queue.submit(3);
    expect(started.keys, [1]);
    started[1]!.complete(1);
    await pumpEventQueue();
    expect(shown, [1]);
    expect(started.keys, [1, 3]);
    started[3]!.complete(3);
    await pumpEventQueue();
    expect(shown, [1, 3]);
    expect(released, isEmpty);
    queue.dispose();
  });

  test('retired epochs cannot publish and failure advances to pending work', () async {
    final started = <int, Completer<int?>>{};
    final shown = <int>[];
    final released = <int>[];
    final requests = <int>[];
    final queue = VelloFrameQueue<int, int>(
      (key) => (started[key] = Completer<int?>()).future,
      publish: (_, result) => shown.add(result),
      releaseRequest: requests.add,
      releaseResult: released.add,
      equivalent: (a, b) => a == b,
    );
    queue.submit(1);
    queue.submit(2);
    queue.invalidate();
    queue.submit(3);
    started[1]!.complete(1);
    await pumpEventQueue();
    expect(released, [1]);
    expect(shown, isEmpty);
    expect(requests, [2, 1]);
    queue.submit(4);
    started[3]!.completeError(StateError('upload failed'));
    await pumpEventQueue();
    expect(started.keys, [1, 3, 4]);
    queue.dispose();
    started[4]!.complete(4);
    await pumpEventQueue();
    expect(released, [1, 4]);
    expect(shown, isEmpty);
  });
}
