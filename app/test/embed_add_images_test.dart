import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter_test/flutter_test.dart';

class _Item extends Fake implements core.IntakeItem {}

class _Flow extends AddImages {
  final reads = <String>[];
  final profiles = <Uint8List?>[];
  final messages = <String>[];
  final progress = <bool>[];
  final commits = <List<core.IntakeItem>>[];
  final failures = <String, core.SkipReason>{};
  final block = Completer<void>();
  String? pause;
  Uint8List? compressed;
  bool decodeRequested = false;
  bool busy = false;
  int inflates = 0;
  int active = 0;
  final entered = Completer<void>();

  Future<void> step(String state) async {
    expect(++active, 1);
    if (pause == state) {
      entered.complete();
      await block.future;
    }
    active--;
  }

  @override
  core.AddBudget capture() {
    if (pause == 'captured') cancel();
    return const core.AddBudget(
      embedsLeft: 200,
      bytesLeft: 100 << 20,
      hashes: [],
    );
  }

  core.IntakeResult ready() => core.IntakeResult(
    item: _Item(),
    sha256: Uint8List(32)..[0] = reads.length,
    cost: 1,
  );

  @override
  Future<core.IntakeResult> intake(
    String path,
    core.AddBudget budget,
    Uint8List? icc,
  ) async {
    reads.add(path);
    profiles.add(icc);
    await step('reading');
    if (failures[path] case final reason?) throw reason;
    if (compressed != null && icc == null) {
      return core.IntakeResult(
        needsIcc: compressed,
        sha256: Uint8List(0),
        cost: 0,
      );
    }
    if (decodeRequested) {
      return core.IntakeResult(
        needsDecode: core.DecodeImage(
          bytes: Uint8List(0),
          width: 1,
          height: 1,
          offsetX: 0,
          offsetY: 0,
          orientation: 6,
          jpeg: true,
          name: path,
        ),
        sha256: Uint8List(0),
        cost: 0,
      );
    }
    return ready();
  }

  @override
  Future<Uint8List> inflate(Uint8List data) async {
    inflates++;
    await step('inflating');
    return super.inflate(data);
  }

  @override
  Future<core.IntakeResult> decode(
    core.DecodeImage image,
    core.AddBudget budget,
  ) async {
    await step('decoding');
    if (pause == 'next') scheduleMicrotask(cancel);
    return ready();
  }

  @override
  core.AddOutcome commit(List<core.IntakeItem> items) {
    commits.add(List.of(items));
    return core.AddOutcome(
      status: busy ? core.AddStatus.busy : core.AddStatus.added,
      added: Uint32List(busy ? 0 : items.length),
      skipped: const [],
    );
  }

  @override
  Future<void> waitForLift() async {
    await step('waiting');
    busy = false;
  }

  @override
  void showMessage(String message) => messages.add(message);

  @override
  void showProgress(bool visible) => progress.add(visible);
}

void main() {
  test('picker cancellation stays silent', () async {
    final flow = _Flow();
    await flow.run([]);
    expect(flow.reads, isEmpty);
    expect(flow.messages, isEmpty);
    expect(flow.progress, isEmpty);
    expect(flow.commits, isEmpty);
  });

  test('only the first twenty images count, including damaged images', () async {
    final flow = _Flow()..pause = 'reading';
    flow.failures.addAll({
      '0': core.SkipReason.damaged,
      for (final i in [1, 3, 5]) '$i': core.SkipReason.notImage,
    });
    final pending = flow.run(List.generate(26, (i) => '$i'));
    await flow.entered.future;
    expect(flow.reads, ['0']);
    flow.pause = null;
    flow.block.complete();
    await pending;
    expect(flow.reads, List.generate(23, (i) => '$i'));
    expect(flow.commits.single, hasLength(19));
    expect(flow.messages, [
      "Added 19 of 26. Skipped 3 files that aren't PNG or JPEG images, 1 damaged image, and 3 because you can add up to 20 images at once.",
    ]);
  });

  test(
    'later files still fit and the skip summary follows reason order',
    () async {
      final flow = _Flow();
      flow.failures.addAll({
        '0': core.SkipReason.byteLimit,
        '1': core.SkipReason.unreadable,
        '2': core.SkipReason.tooLarge,
        '3': core.SkipReason.damaged,
        '4': core.SkipReason.notImage,
      });
      await flow.run(List.generate(30, (i) => '$i'));
      expect(flow.commits.single, isNotEmpty);
      final summary = flow.messages.single.toLowerCase();
      var start = 0;
      for (final reason in [
        'png',
        'damaged',
        'megapixels',
        'read',
        '20 images',
        'no room',
      ]) {
        final index = summary.indexOf(reason, start);
        expect(index, greaterThanOrEqualTo(start), reason: summary);
        start = index + reason.length;
      }
    },
  );

  testWidgets('progress starts after a second and clears on cancel', (
    tester,
  ) async {
    final flow = _Flow()..pause = 'reading';
    final pending = flow.run(['x']);
    await tester.pump(const Duration(milliseconds: 999));
    expect(flow.progress, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(flow.progress, [true]);
    flow.cancel();
    flow.block.complete();
    await tester.pump();
    await pending;
    expect(flow.progress, [true, false]);
  });

  for (final state in [
    'captured',
    'reading',
    'inflating',
    'decoding',
    'next',
    'waiting',
  ]) {
    test('cancel during $state leaves no successful commit', () async {
      final flow = _Flow()
        ..pause = state
        ..compressed = Uint8List.fromList(zlib.encode([1, 2]))
        ..decodeRequested = true
        ..busy = true;
      final pending = flow.run(['a', 'b']);
      if (!['captured', 'next'].contains(state)) {
        await flow.entered.future;
        flow.cancel();
      }
      flow.block.complete();
      await pending;
      expect(flow.commits, hasLength(state == 'waiting' ? 1 : 0));
      expect(flow.messages, isEmpty);
    });
  }

  test('busy retries the same items after lift', () async {
    final flow = _Flow()
      ..busy = true
      ..pause = 'waiting';
    final pending = flow.run(['a']);
    await flow.entered.future;
    expect(flow.commits, hasLength(1));
    flow.block.complete();
    await pending;
    expect(flow.commits, hasLength(2));
    expect(flow.commits.last, flow.commits.first);
    expect(flow.reads, ['a']);
  });

  const cap = 8 << 20;
  for (final size in [128, cap, cap + 1, cap * 4]) {
    test('one bounded inflate and retry for $size raw bytes', () async {
      final raw = Uint8List(size)..[0] = 99;
      final flow = _Flow()..compressed = Uint8List.fromList(zlib.encode(raw));
      await flow.run(['sample']);
      expect(flow.inflates, 1);
      expect(flow.reads, ['sample', 'sample']);
      expect(flow.profiles.first, isNull);
      expect(flow.profiles.last, hasLength(size > cap ? 0 : size));
      if (size <= cap) expect(flow.profiles.last!.first, 99);
      expect(flow.commits.single, hasLength(1));
    });
  }
  test('overlarge compressed profile never enters the inflater', () async {
    final flow = _Flow()..compressed = Uint8List(cap + 1);
    await flow.run(['sample']);
    expect(flow.inflates, 0);
    expect(flow.profiles.last, isEmpty);
  });
}
