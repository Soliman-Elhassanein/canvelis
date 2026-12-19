import 'dart:async';
import 'dart:io';

import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_drop.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:super_clipboard/super_clipboard.dart';
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

const _area = Rect.fromLTRB(80, 100, 800, 700);
const _point = Offset(300, 400);

class _Progress extends Fake implements ReadProgress {}

class _Item extends DropItem {
  _Item(Uri uri, {Future<Uri>? pending}) : dataReader = _Reader(uri, pending);

  Uri get uri => dataReader.uri;
  int get reads => dataReader.reads;

  @override
  final _Reader dataReader;

  @override
  Object? get localData => null;

  @override
  List<PlatformFormat> get platformFormats =>
      Formats.fileUri.codec.decodingFormats;

  @override
  bool canProvide(DataFormat format) => dataReader.canProvide(format);
}

class _Reader extends Fake implements DataReader {
  _Reader(this.uri, this.pending);

  final Uri uri;
  final Future<Uri>? pending;
  int reads = 0;

  @override
  bool canProvide(DataFormat format) => format == Formats.fileUri;

  @override
  ReadProgress? getValue<T extends Object>(
    ValueFormat<T> format,
    AsyncValueChanged<T?> onValue, {
    ValueChanged<Object>? onError,
  }) {
    if (!identical(format, Formats.fileUri)) return null;
    reads++;
    (pending ?? Future.value(uri)).then((value) => onValue(value as T));
    return _Progress();
  }
}

class _Session extends DropSession {
  _Session(this.items);

  @override
  final List<DropItem> items;

  @override
  Listenable get onDisposed => const AlwaysStoppedAnimation(0.0);

  @override
  Set<DropOperation> get allowedOperations => {DropOperation.copy};
}

PerformDropEvent _event(Offset point, List<_Item> items) => PerformDropEvent(
  session: _Session(items),
  position: DropPosition(local: point, global: point),
  acceptedOperation: DropOperation.copy,
);

_Item _file(String path) => _Item(File(path).absolute.uri);
const _image = 'test/fixtures/embeds/clean/opaque.png';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('the phone drop label stays clear of the pen palette', (
    tester,
  ) async {
    const palette = Rect.fromLTWH(7, 118, 154, 154);
    await tester.pumpWidget(
      const MaterialApp(
        home: Material(
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 248,
              height: 594,
              child: DropHint(point: Offset(180, 300), palette: palette),
            ),
          ),
        ),
      ),
    );
    final label = tester.getRect(find.text('Drop to add images'));
    expect(label.overlaps(palette), isFalse);
    expect(label.top, greaterThanOrEqualTo(332));
    expect(label.bottom, lessThanOrEqualTo(594));
  });

  core.FrameOut frame() =>
      core.frame(width: 1100, height: 800, frameIntervalUs: BigInt.zero);

  setUp(() {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    frame();
  });

  test(
    'excluded dock, inspector and outside points request no provider data',
    () async {
      final item = _file(_image);
      for (final point in [
        const Offset(40, 400),
        const Offset(850, 400),
        const Offset(500, 70),
      ]) {
        final event = _event(point, [item]);
        expect(canDropImages(_area, event.session, point), isFalse);
        await performImageDrop(
          _area,
          event,
          (_, _) async => fail('outside canvas'),
        );
      }
      expect(item.reads, 0);
      expect(core.listEmbeds(), isEmpty);
    },
  );

  test(
    'waits for providers and adds at the drop point in one undo step',
    () async {
      final provider = Completer<Uri>();
      final first = _Item(File(_image).absolute.uri, pending: provider.future);
      final second = _file(_image);
      final messages = <String>[];
      final event = _event(_point, [
        first,
        second,
        _file(_image),
        _file('pubspec.yaml'),
        _file('analysis_options.yaml'),
      ]);
      expect(canDropImages(_area, event.session, _point), isTrue);
      final drop = performImageDrop(
        _area,
        event,
        (point, read) => AddImages(
          at: (point.dx, point.dy),
          onMessage: messages.add,
        ).runTransfer(read),
      );
      expect(first.reads, 1);
      expect(second.reads, 1);
      expect(core.listEmbeds(), isEmpty);
      provider.complete(first.uri);
      await drop;

      final rects = [
        for (final embed in frame().pinnedEmbeds)
          Rect.fromLTWH(
            embed.rect[0],
            embed.rect[1],
            embed.rect[2],
            embed.rect[3],
          ),
      ]..sort((a, b) => a.left.compareTo(b.left));
      expect(rects, hasLength(3));
      expect(
        rects.first.expandToInclude(rects.last).center.dx,
        closeTo(_point.dx, .01),
      );
      expect(rects.first.center.dy, closeTo(_point.dy, .01));
      expect(rects.first.right, closeTo(rects[1].left, .01));
      expect(messages, ["Added 3 of 5. 2 files aren't PNG or JPEG images."]);

      core.undo();
      expect(core.listEmbeds(), isEmpty);
    },
  );

  test('drops of 26 images commit only the first 20', () async {
    final messages = <String>[];
    await performImageDrop(
      _area,
      _event(_point, List.generate(26, (_) => _file(_image))),
      (point, read) => AddImages(
        at: (point.dx, point.dy),
        onMessage: messages.add,
      ).runTransfer(read),
    );
    expect(core.listEmbeds(), hasLength(20));
    expect(messages, [
      'Added 20 of 26. Skipped 6 because you can add up to 20 images at once.',
    ]);
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });

  test(
    'network URLs and remote file authorities never reach file intake',
    () async {
      final items = [
        _Item(Uri.parse('https://example.invalid/a.png')),
        _Item(Uri.parse('file://server/a.png')),
        _Item(Uri.parse('file:///tmp/a%00.png')),
      ];
      final messages = <String>[];
      await performImageDrop(
        _area,
        _event(_point, items),
        (point, read) => AddImages(
          at: (point.dx, point.dy),
          onMessage: messages.add,
        ).runTransfer(read),
      );
      expect(core.listEmbeds(), isEmpty);
      expect(messages, ['Canvelis can add PNG and JPEG images.']);
    },
  );
}
