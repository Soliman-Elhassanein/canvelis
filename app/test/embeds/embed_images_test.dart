import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/frames.dart';

Map<int, ui.Size> _view(Set<int> ids, {double side = 64}) => {for (final id in ids) id: ui.Size.square(side)};

class _FixedHolder implements PictureHolder {
  _FixedHolder(this.held);

  int held;

  @override
  int get bytes => held;

  @override
  void letGo(Kept rank, int bytes) {}
}

ui.Image _rectImage(int width, int height) {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder);
  return recorder.endRecording().toImageSync(width, height);
}

Future<void> _settle() async {
  await pumpEventQueue();
  await Future<void>.delayed(const Duration(milliseconds: 5));
  await pumpEventQueue();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();

  test('rounds physical size up and keeps the smaller image until ready', () async {
    var ready = Completer<void>();
    final images = EmbedImages((_) => png)..onChanged = () => ready.complete();
    addTearDown(images.dispose);
    expect(images.lookup(1, 8, 2), isNull);
    await ready.future;
    final small = images.lookup(1, 8, 2)!;
    expect(small.width, 16);
    ready = Completer<void>();
    expect(images.lookup(1, 8.1, 2), same(small));
    await ready.future;
    expect(images.lookup(1, 8.1, 2)!.width, 32);
    ready = Completer<void>();
    images.lookup(1, 400, 3);
    await ready.future;
    expect(images.lookup(1, 400, 3)!.width, 64);
  });

  test('evicts least recently drawn pixels within the byte budget', () async {
    const bytes = 64 * 48 * 4;
    final images = EmbedImages((_) => png, memory: PictureMemory(limit: 2 * bytes));
    addTearDown(images.dispose);
    for (final id in [1, 2, 3]) {
      final ready = Completer<void>();
      images.onChanged = ready.complete;
      if (id == 3) expect(images.lookup(1, 64, 1), isNotNull);
      images.lookup(id, 64, 1);
      await ready.future;
    }
    expect(images.lookup(1, 64, 1), isNotNull);
    expect(images.lookup(3, 64, 1), isNotNull);
    expect(images.lookup(2, 64, 1), isNull);
  });

  test('a closed canvas ignores pending decodes and drops queued reads', () async {
    final reads = <int>[];
    final images = EmbedImages((id) {
      reads.add(id);
      return png;
    })..onChanged = () => fail('Repaint after disposal');
    images.lookup(1, 64, 1);
    images.lookup(2, 64, 1);
    images.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(reads, [1]);
    expect(images.lookup(1, 64, 1), isNull);
  });

  test('a PDF picture is drawn again once its view has moved', () async {
    var ready = Completer<void>();
    final drawn = <(int, int)>[];
    final images = EmbedImages((_) => fail('a PDF has no image bytes'))
      ..onChanged = () {
        if (!ready.isCompleted) ready.complete();
      }
      ..drawPdf = (id, side) async {
        drawn.add((id, side));
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder);
        return recorder.endRecording().toImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);
    images.lookup(~7, 100, 1);
    await ready.future;
    expect(images.lookup(~7, 100, 1)!.width, 128);
    ready = Completer<void>();
    images.forgetPdf(7);
    ready = Completer<void>();
    final old = images.lookup(~7, 100, 1);
    expect(old, isNotNull);
    expect(images.has(~7), isFalse);
    await ready.future;
    expect(images.has(~7), isTrue);
    expect(images.lookup(~7, 100, 1), isNot(same(old)));
    expect(drawn, [(7, 128), (7, 128)]);
    images.forgetPdf(7, discard: true);
    expect(images.lookup(~7, 100, 1), isNull);
  });

  test('an old PDF picture stays until the largest size asked for is there', () async {
    final gates = <Completer<void>>[];
    final images = EmbedImages((_) => fail('a PDF has no image bytes'))
      ..drawPdf = (id, side) async {
        gates.add(Completer());
        await gates.last.future;
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder);
        return recorder.endRecording().toImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);
    Future<void> draw() async {
      gates.last.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    for (final (side, width) in [(60.0, 64), (500.0, 512)]) {
      images.lookup(~7, side, 1);
      await draw();
      expect(images.lookup(~7, side, 1)!.width, width);
    }
    images.forgetPdf(7);
    images.lookup(~7, 60, 1);
    expect(images.lookup(~7, 500, 1)!.width, 512);
    await draw();
    expect(images.lookup(~7, 500, 1)!.width, 512);
    expect((images.has(~7), gates.length), (false, 4));
    await draw();
    expect(images.lookup(~7, 500, 1)!.width, 512);
    expect((images.has(~7), gates.length), (true, 4));
    expect(images.lookup(~7, 60, 1)!.width, 512, reason: 'the old small picture is gone too');
  });

  test('a picture out of view is not read until it is back, and one in a list waits its turn', () async {
    final reads = <int>[];
    final frames = Frames();
    final images = EmbedImages((id) {
      reads.add(id);
      return png;
    }, frames: frames);
    addTearDown(images.dispose);
    Future<void> read(int count) async {
      while (frames.asked.length < count) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    images
      ..follow(_view({1}))
      ..lookup(1, 64, 1)
      ..lookup(2, 64, 1)
      ..lookup(3, 64, 1)
      ..lookup(4, 64, 1)
      ..follow(_view({1, 3}), listed: {4});
    await read(3);
    await pumpEventQueue();
    expect(reads, [1, 3, 4]);
    images.follow(_view({2}));
    await read(4);
    expect(reads, [1, 3, 4, 2]);
    expect(frames.asked.toSet(), {FrameReason.image});
  });

  test('remembers a broken asset across zoom levels', () async {
    var reads = 0;
    final ready = Completer<void>();
    final images = EmbedImages((_) {
      reads++;
      return Uint8List(10);
    })..onChanged = ready.complete;
    addTearDown(images.dispose);
    images.lookup(2, 50, 1);
    await ready.future;
    expect(images.failed(2), isTrue);
    expect(images.lookup(2, 200, 1), isNull);
    expect(reads, 1);
  });

  test('exact lookup preserves nearest resolution choice and exact-key recency', () async {
    const bigBytes = 128 * 64 * 4;
    const smallBytes = 64 * 32 * 4;
    final gates = <Completer<void>>[];
    final images = EmbedImages((_) => fail('PDF only'), memory: PictureMemory(limit: 4 * 512 * 256 * 4))
      ..drawPdf = (id, side) async {
        final gate = Completer<void>();
        gates.add(gate);
        await gate.future;
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);

    Future<void> finishNext() async {
      while (gates.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      gates.removeAt(0).complete();
      await _settle();
    }

    for (final side in [64.0, 256.0, 512.0]) {
      images.lookup(~1, side, 1);
      await finishNext();
    }
    expect(images.lookup(~1, 64, 1)!.width, 64);
    expect(images.lookup(~1, 100, 1)!.width, 256);
    expect(images.lookup(~1, 500, 1)!.width, 512);
    expect(images.lookup(~1, 1000, 1)!.width, 512);
    gates.removeAt(0).complete();
    await _settle();

    final recency = EmbedImages((_) => fail('PDF only'), memory: PictureMemory(limit: 2 * bigBytes + smallBytes))
      ..drawPdf = (id, side) async => _rectImage(side, side ~/ 2);
    addTearDown(recency.dispose);
    for (final (id, side) in [(1, 64.0), (1, 128.0), (2, 128.0)]) {
      final ready = Completer<void>();
      recency.onChanged = ready.complete;
      recency.lookup(~id, side, 1);
      await ready.future;
    }
    expect(recency.lookup(~1, 64, 1)!.width, 64);
    final thirdReady = Completer<void>();
    recency.onChanged = () {
      if (!thirdReady.isCompleted) thirdReady.complete();
    };
    recency.lookup(~3, 128, 1);
    await thirdReady.future;
    recency.onChanged = null;
    expect(recency.lookup(~1, 64, 1)!.width, 64);
    expect(recency.lookup(~1, 128, 1)!.width, 64);
    expect(recency.lookup(~2, 128, 1)!.width, 128);
  });

  test('exact hit on an outdated PDF still triggers redraw and swaps old image', () async {
    final gates = <Completer<void>>[];
    final drawn = <(int, int)>[];
    final images = EmbedImages((_) => fail('PDF only'))
      ..drawPdf = (id, side) async {
        drawn.add((id, side));
        final gate = Completer<void>();
        gates.add(gate);
        await gate.future;
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);
    images.lookup(~9, 128, 1);
    gates.removeAt(0).complete();
    await _settle();
    final first = images.lookup(~9, 128, 1)!;
    expect(first.width, 128);
    images.forgetPdf(9);
    expect(images.lookup(~9, 128, 1), same(first));
    expect(images.has(~9), isFalse);
    gates.removeAt(0).complete();
    await _settle();
    final second = images.lookup(~9, 128, 1)!;
    expect(second, isNot(same(first)));
    expect(images.has(~9), isTrue);
    await _settle();
    expect(drawn, [(9, 128), (9, 128)]);
  });

  test('offscreen and unlisted completions after pressure are discarded and reload cleanly', () async {
    final started = <int, Completer<void>>{};
    final release = <int, Completer<void>>{};
    final drawn = <int>[];
    var changes = 0;
    final images = EmbedImages((_) => fail('PDF only'))
      ..onChanged = () {
        changes++;
      }
      ..drawPdf = (id, side) async {
        drawn.add(id);
        started.putIfAbsent(id, Completer.new).complete();
        await release.putIfAbsent(id, Completer.new).future;
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);

    images
      ..follow(_view({~1}, side: 128))
      ..lookup(~1, 128, 1);
    await started[1]!.future;
    final beforeOffscreen = changes;
    images.follow(const {});
    images.memory.relieve(hidden: false);
    release[1]!.complete();
    await _settle();
    expect(images.bytes, 0);
    expect(images.has(~1), isFalse);
    expect(images.memory.used, 0);
    expect(changes, beforeOffscreen);

    started
      ..clear()
      ..addAll({2: Completer<void>()});
    release
      ..clear()
      ..addAll({2: Completer<void>()});
    images
      ..follow(const {}, listed: {~2})
      ..lookup(~2, 128, 1);
    await started[2]!.future.timeout(const Duration(milliseconds: 500));
    final beforeUnlisted = changes;
    images.follow(const {}, listed: const {});
    images.memory.relieve(hidden: false);
    release[2]!.complete();
    await _settle();
    expect(images.bytes, 0);
    expect(images.has(~2), isFalse);
    expect(changes, beforeUnlisted);

    started
      ..clear()
      ..addAll({1: Completer<void>()});
    release
      ..clear()
      ..addAll({1: Completer<void>()});
    images
      ..follow(_view({~1}, side: 128))
      ..lookup(~1, 128, 1);
    await started[1]!.future.timeout(const Duration(milliseconds: 500));
    release[1]!.complete();
    await _settle();
    expect(images.has(~1), isTrue);
    expect(drawn, [1, 2, 1]);
  });

  test('listed completion is kept when room remains and discarded when budget is full', () async {
    const itemBytes = 128 * 128 * 4;
    final memory = PictureMemory(limit: 2 * itemBytes);
    final started = <int, Completer<void>>{3: Completer<void>(), 2: Completer<void>(), 4: Completer<void>()};
    final release = <int, Completer<void>>{3: Completer<void>(), 2: Completer<void>(), 4: Completer<void>()};
    final draws = <int>[];
    final images = EmbedImages((_) => fail('PDF only'), memory: memory)
      ..drawPdf = (id, side) async {
        draws.add(id);
        started[id]!.complete();
        await release[id]!.future;
        return _rectImage(side, side);
      };
    addTearDown(images.dispose);

    images
      ..follow(const {}, listed: {~3})
      ..lookup(~3, 128, 1);
    await started[3]!.future.timeout(const Duration(milliseconds: 500));
    memory.relieve(hidden: false);
    release[3]!.complete();
    await _settle();
    expect(images.has(~3), isTrue);
    expect(images.bytes, itemBytes);

    images
      ..follow(const {}, listed: {~2, ~3})
      ..lookup(~2, 128, 1);
    await started[2]!.future.timeout(const Duration(milliseconds: 500));
    final pressure = _FixedHolder(itemBytes);
    memory.join(pressure);
    release[2]!.complete();
    await _settle();
    expect(images.has(~2), isFalse);
    expect(images.has(~3), isTrue);
    expect(memory.used, 2 * itemBytes);
    expect(draws, [3, 2]);
    memory.leave(pressure);

    images
      ..follow(const {}, listed: {~3, ~4})
      ..lookup(~4, 128, 1);
    await started[4]!.future.timeout(const Duration(milliseconds: 500));
    final full = _FixedHolder(2 * itemBytes);
    memory.join(full);
    memory.relieve(hidden: false);
    release[4]!.complete();
    await _settle();
    expect(images.has(~4), isFalse);
    expect(images.has(~3), isFalse);
    expect(memory.used, 2 * itemBytes);
    expect(draws, [3, 2, 4]);
    memory.leave(full);
  });

  test('visible completion after warning stays and oversized completion retries at capped size', () async {
    final memory = PictureMemory(limit: 1100000);
    final started = <int, Completer<void>>{};
    final release = <int, Completer<void>>{};
    final calls = <(int, int)>[];
    final images = EmbedImages((_) => fail('PDF only'), memory: memory)
      ..drawPdf = (id, side) async {
        calls.add((id, side));
        started.putIfAbsent(side, Completer.new).complete();
        await release.putIfAbsent(side, Completer.new).future;
        return _rectImage(side, side);
      };
    addTearDown(images.dispose);

    images
      ..follow(_view({~1}, side: 128))
      ..lookup(~1, 128, 1);
    await started[128]!.future;
    memory.relieve(hidden: false);
    release[128]!.complete();
    await _settle();
    expect(images.has(~1), isTrue);
    expect(images.lookup(~1, 128, 1)!.width, 128);

    calls.clear();
    started
      ..clear()
      ..addAll({512: Completer<void>(), 256: Completer<void>()});
    release
      ..clear()
      ..addAll({512: Completer<void>(), 256: Completer<void>()});
    images
      ..follow(_view({~2}, side: 512))
      ..lookup(~2, 512, 1);
    await started[512]!.future;
    memory.gpuShare = 700000;
    images.follow(_view({~2}, side: 512));
    memory.relieve(hidden: false);
    release[512]!.complete();
    await started[256]!.future.timeout(const Duration(milliseconds: 250));
    release[256]!.complete();
    await _settle();
    expect(images.lookup(~2, 512, 1)!.width, 256);
    expect(memory.used, lessThanOrEqualTo(memory.limit));
    expect(calls, [(2, 512), (2, 256)]);
  });

  test('shrinking completion drops old copy under pressure and obsolete shrink is discarded', () async {
    const bigBytes = 512 * 256 * 4;
    const smallBytes = 256 * 128 * 4;
    final memory = PictureMemory(limit: bigBytes);
    final gates = <int, Completer<void>>{};
    final started = <int, Completer<void>>{};
    final calls = <int>[];
    final images = EmbedImages((_) => fail('PDF only'), memory: memory)
      ..drawPdf = (id, side) async {
        calls.add(side);
        if (gates[side] case final gate?) {
          started.putIfAbsent(side, Completer.new).complete();
          await gate.future;
        }
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);

    images
      ..follow({~1: const ui.Size(512, 256)})
      ..lookup(~1, 512, 1);
    await _settle();
    expect(images.bytes, bigBytes);

    gates[256] = Completer<void>();
    final pressure = _FixedHolder(smallBytes * 2);
    memory.join(pressure);
    images.follow({~1: const ui.Size(256, 128)});
    await started[256]!.future;
    memory.relieve(hidden: false);
    gates[256]!.complete();
    await _settle();
    expect(images.bytes, smallBytes);
    expect(images.lookup(~1, 256, 1)!.width, 256);
    expect(calls, [512, 256]);
    memory.leave(pressure);

    final obsolete = EmbedImages((_) => fail('PDF only'), memory: PictureMemory(limit: bigBytes + smallBytes))
      ..drawPdf = (id, side) async {
        if (gates[side] case final gate?) {
          started.putIfAbsent(side, Completer.new).complete();
          await gate.future;
        }
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(obsolete.dispose);
    gates.clear();
    started.clear();
    obsolete
      ..follow({~1: const ui.Size(512, 256)})
      ..lookup(~1, 512, 1);
    await _settle();
    expect(obsolete.bytes, bigBytes);

    gates[256] = Completer<void>();
    final pressure2 = _FixedHolder(smallBytes * 2);
    obsolete.memory.join(pressure2);
    obsolete.follow({~1: const ui.Size(256, 128)});
    await started[256]!.future;
    obsolete.memory.leave(pressure2);
    obsolete.follow({~1: const ui.Size(512, 256)});
    obsolete.memory.relieve(hidden: false);
    gates[256]!.complete();
    await _settle();
    expect(obsolete.bytes, bigBytes);
    expect(obsolete.lookup(~1, 512, 1)!.width, 512);
  });

  test('hidden relieve discards completion and resume wakes pending work only when still wanted', () async {
    final started = <int, Completer<void>>{1: Completer<void>(), 2: Completer<void>()};
    final release = <int, Completer<void>>{1: Completer<void>(), 2: Completer<void>()};
    var calls = 0;
    final images = EmbedImages((_) => fail('PDF only'))
      ..drawPdf = (id, side) async {
        calls++;
        started[calls]!.complete();
        await release[calls]!.future;
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);

    images
      ..follow(_view({~1}, side: 128))
      ..lookup(~1, 128, 1);
    await started[1]!.future;
    images.memory.relieve(hidden: true);
    release[1]!.complete();
    await _settle();
    expect(images.bytes, 0);
    expect(images.has(~1), isFalse);
    expect(images.memory.used, 0);

    images.memory.resume();
    await started[2]!.future.timeout(const Duration(milliseconds: 250));
    release[2]!.complete();
    await _settle();
    expect(images.has(~1), isTrue);
    expect(images.bytes, 128 * 64 * 4);
    expect(calls, 2);

    var goneCalls = 0;
    final goneStarted = Completer<void>();
    final goneRelease = Completer<void>();
    final gone = EmbedImages((_) => fail('PDF only'))
      ..drawPdf = (id, side) async {
        goneCalls++;
        goneStarted.complete();
        await goneRelease.future;
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(gone.dispose);
    gone
      ..follow(_view({~1}, side: 128))
      ..lookup(~1, 128, 1);
    await goneStarted.future;
    gone.memory.relieve(hidden: true);
    gone.follow(const {});
    gone.memory.resume();
    goneRelease.complete();
    await _settle();
    expect(gone.bytes, 0);
    expect(gone.has(~1), isFalse);
    expect(goneCalls, 1);
  });

  test('PDF edit under pressure refreshes visible and discards offscreen redraw', () async {
    final gates = <Completer<void>>[];
    final started = <Completer<void>>[];
    final calls = <int>[];
    final images = EmbedImages((_) => fail('PDF only'))
      ..drawPdf = (id, side) async {
        calls.add(side);
        final start = Completer<void>()..complete();
        final gate = Completer<void>();
        started.add(start);
        gates.add(gate);
        await gate.future;
        return _rectImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);

    images
      ..follow(_view({~7}, side: 128))
      ..lookup(~7, 128, 1);
    await started.last.future;
    gates.last.complete();
    await _settle();
    final first = images.lookup(~7, 128, 1)!;

    images.forgetPdf(7);
    images.lookup(~7, 128, 1);
    while (gates.length < 2) {
      await Future<void>.delayed(Duration.zero);
    }
    images.memory.relieve(hidden: false);
    gates.last.complete();
    await _settle();
    final second = images.lookup(~7, 128, 1)!;
    expect(second, isNot(same(first)));
    expect(images.has(~7), isTrue);

    images.forgetPdf(7);
    images.lookup(~7, 128, 1);
    while (gates.length < 3) {
      await Future<void>.delayed(Duration.zero);
    }
    images.follow(const {});
    images.memory.relieve(hidden: false);
    gates.last.complete();
    await _settle();
    expect(images.has(~7), isFalse);
    expect(images.bytes, 0);
    expect(calls, [128, 128, 128]);
    images
      ..follow(_view({~7}, side: 128))
      ..lookup(~7, 128, 1);
    while (gates.length < 4) {
      await Future<void>.delayed(Duration.zero);
    }
    gates.last.complete();
    await _settle();
    expect(images.has(~7), isTrue);
    expect(calls, [128, 128, 128, 128]);
  });

  test('fixed-size PDF shrink race neither double counts bytes nor loops', () async {
    const fixedBytes = 512 * 256 * 4;
    final memory = PictureMemory(limit: fixedBytes);
    var calls = 0;
    final images = EmbedImages((_) => fail('PDF only'), memory: memory)
      ..drawPdf = (id, side) async {
        calls++;
        if (calls > 10) fail('decode loop');
        return _rectImage(512, 256);
      };
    addTearDown(images.dispose);

    images
      ..follow({~1: const ui.Size(512, 256)})
      ..lookup(~1, 512, 1);
    await _settle();
    expect(images.bytes, fixedBytes);

    final pressure = _FixedHolder(fixedBytes ~/ 2);
    memory.join(pressure);
    images.follow({~1: const ui.Size(256, 128)});
    await _settle();
    expect(images.bytes, fixedBytes);
    expect(images.has(~1), isTrue);
    expect(calls, lessThanOrEqualTo(2));
    memory.leave(pressure);
  });

  test('real PNG decode dropped after pan and warning leaves zero bytes', () async {
    final images = EmbedImages((_) => png);
    addTearDown(images.dispose);
    images
      ..follow(_view({1}, side: 64))
      ..lookup(1, 64, 1)
      ..follow(const {});
    images.memory.relieve(hidden: false);
    await _settle();
    expect(images.bytes, 0);
    expect(images.has(1), isFalse);
  });

  test('exact lookups inspect one key per call across many cached photos', () async {
    const count = 48;
    final memory = PictureMemory(limit: 64 * 128 * 64 * 4);
    final images = EmbedImages((_) => fail('PDF only'), memory: memory)
      ..drawPdf = (id, side) async => _rectImage(side, side ~/ 2);
    addTearDown(images.dispose);
    final view = {for (var i = 1; i <= count; i++) ~i: const ui.Size(128, 64)};
    images.follow(view);
    for (var i = 1; i <= count; i++) {
      images.lookup(~i, 128, 1);
    }
    while (List.generate(count, (i) => ~(i + 1)).any((id) => !images.has(id))) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    final before = images.debugInspectedKeys;
    for (var i = 1; i <= count; i++) {
      expect(images.lookup(~i, 128, 1)!.width, 128);
    }
    expect(images.debugInspectedKeys - before, count);
  });

  test('workload keeps exact lookup, pressure warnings, pan, zoom and return to sharp clean', () async {
    const count = 48;
    const itemBytes = 128 * 64 * 4;
    const bigBytes = 256 * 128 * 4;
    final failures = <String>[];

    Future<void> runPass(String phase) async {
      final memory = PictureMemory(limit: count * itemBytes + 8 * bigBytes);
      var decodes = 0;
      Completer<void>? gate;
      Completer<void>? started;
      final images = EmbedImages((_) => fail('PDF only'), memory: memory)
        ..drawPdf = (id, side) async {
          decodes++;
          started?.complete();
          if (gate != null) await gate.future;
          return _rectImage(side, side ~/ 2);
        };

      final startView = {for (var i = 1; i <= count; i++) ~i: const ui.Size(128, 64)};
      final listedIds = {for (var i = 49; i <= 54; i++) ~i};
      images.follow(startView, listed: listedIds);
      for (var i = 1; i <= count; i++) {
        images.lookup(~i, 128, 1);
      }
      for (final id in listedIds) {
        images.lookup(id, 128, 1);
      }
      final coldDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (List.generate(count, (i) => ~(i + 1)).any((id) => !images.has(id)) && DateTime.now().isBefore(coldDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await _settle();

      final keysBefore = images.debugInspectedKeys;
      for (var round = 0; round < 200; round++) {
        for (var i = 1; i <= count; i++) {
          images.lookup(~i, 128, 1);
        }
      }
      final exactKeys = images.debugInspectedKeys - keysBefore;

      gate = Completer<void>();
      started = Completer<void>();
      images
        ..follow({~60: const ui.Size(256, 128)}, listed: listedIds)
        ..lookup(~60, 256, 1);
      await started.future.timeout(const Duration(seconds: 2));
      images.follow({for (var i = 1; i <= 8; i++) ~i: const ui.Size(128, 64)}, listed: listedIds);
      memory.relieve(hidden: false);
      gate.complete();
      gate = null;
      started = null;
      await _settle();
      final offscreenLeaked = images.has(~60);

      gate = Completer<void>();
      started = Completer<void>();
      images
        ..follow({~61: const ui.Size(256, 128)})
        ..lookup(~61, 256, 1);
      await started.future.timeout(const Duration(seconds: 2));
      memory.relieve(hidden: true);
      gate.complete();
      gate = null;
      started = null;
      await _settle();
      final hiddenBytes = memory.used;

      final returnIds = [for (var i = 1; i <= 8; i++) ~i];
      images.follow({for (final id in returnIds) id: const ui.Size(128, 64)});
      memory.resume();
      for (final id in returnIds) {
        images.lookup(id, 128, 1);
      }
      final returnDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (returnIds.any((id) => !images.has(id)) && DateTime.now().isBefore(returnDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      final returnedSharp = returnIds.every((id) => images.lookup(id, 128, 1)?.width == 128);
      final withinBudget = memory.used <= memory.limit;
      images.dispose();
      if (exactKeys != 200 * count) failures.add('$phase exactKeys=$exactKeys');
      if (!returnedSharp) failures.add('$phase returnedSharp=false');
      if (!withinBudget) failures.add('$phase withinBudget=false');
      if (hiddenBytes != 0) failures.add('$phase hiddenBytes=$hiddenBytes');
      if (offscreenLeaked) failures.add('$phase offscreenLeaked=true');
      if (decodes > count + listedIds.length + 10) failures.add('$phase totalDecodes=$decodes');
    }

    await runPass('cold');
    await runPass('warm1');
    await runPass('warm2');
    expect(failures, isEmpty);
  });
}
