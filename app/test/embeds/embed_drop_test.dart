import 'dart:async';
import 'dart:io';

import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_drop.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/embeds/text_typing.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:super_clipboard/super_clipboard.dart';
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

import '../support/pump.dart';
import '../support/text_boxes.dart';

const _area = Rect.fromLTRB(80, 100, 800, 700);
const _point = Offset(300, 400);

class _Progress extends Fake implements ReadProgress {}

class _Item extends DropItem {
  _Item(Uri uri, {Future<Uri>? pending}) : dataReader = _Reader(uri, pending);

  _Item.text(String text) : dataReader = _Reader(null, null, text);

  Uri get uri => dataReader.uri!;
  int get reads => dataReader.reads;

  @override
  final _Reader dataReader;

  @override
  Object? get localData => null;

  @override
  List<PlatformFormat> get platformFormats =>
      (dataReader.uri == null ? Formats.plainText : Formats.fileUri)
          .codec
          .decodingFormats;

  @override
  bool canProvide(DataFormat format) => dataReader.canProvide(format);
}

class _Reader extends Fake implements DataReader {
  _Reader(this.uri, this.pending, [this.text]);

  final String? text;
  final Uri? uri;
  final Future<Uri>? pending;
  int reads = 0;

  @override
  bool canProvide(DataFormat format) =>
      format == (uri == null ? Formats.plainText : Formats.fileUri);

  @override
  ReadProgress? getValue<T extends Object>(
    ValueFormat<T> format,
    AsyncValueChanged<T?> onValue, {
    ValueChanged<Object>? onError,
  }) {
    if (!canProvide(format)) return null;
    reads++;
    (pending ?? Future<Object?>.value(text ?? uri)).then(
      (value) => onValue(value as T),
    );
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
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
    await (FontLoader('InstrumentSerif')..addFont(rootBundle.load('assets/fonts/InstrumentSerif-Regular.ttf'))).load();
  });

  setUp(() {
    var registered = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.irondash.engine_context'),
          (_) async {
            if (registered) return Completer<int>().future;
            registered = true;
            return 1;
          },
        );
  });

  test('Windows drops preserve the local drive and reject network shares', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      final items = [
        _Item(Uri.parse('file:///C:/Pictures/first%20photo.png')),
        _Item(Uri.parse('file://server/share/a.png')),
        _Item(Uri.parse('file:////server/share/b.png')),
      ];
      await performImageDrop(_area, _event(_point, items), (_, read) async {
        final inputs = await read();
        expect((inputs.first as ImagePath).path, r'C:\Pictures\first photo.png');
        expect(inputs.skip(1), everyElement(isA<RejectedImage>()));
      });
      expect(items.first.reads, 1);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  const words = 'مرحبا\nبالعالم';
  Future<void> drop(
    WidgetTester tester,
    List<_Item> items, {
    Offset point = _point,
    int? width,
    Finder? on,
  }) async {
    final region = tester.widget<DropRegion>(on ?? find.byType(DropRegion));
    final event = _event(point, items);
    final result = await region.onDropOver(
      DropOverEvent(session: event.session, position: event.position),
    );
    expect(result, DropOperation.copy);
    expect(items.every((item) => item.reads == 0), isTrue);
    await frames(tester);
    expect(
      find.text(
        items.any((item) => item.canProvide(Formats.fileUri))
            ? 'Drop to add images'
            : 'Drop to add text',
      ),
      findsOneWidget,
    );
    if (width != null) await keep(tester, '$width-drop');
    await region.onPerformDrop(event);
    await frames(tester);
    expect(find.byType(DropHint), findsNothing);
  }

  for (final width in [375, 820, 1200]) {
    testWidgets('text drop at $width preserves lines and undoes once', (
      tester,
    ) async {
      await openCanvas(tester, size: Size(width.toDouble(), 800));
      final point = Offset(width / 2, 400);
      await drop(tester, [_Item.text(words)], point: point, width: width);
      final box = onlyText(tester);
      expect(box.rect[0], point.dx);
      expect(core.textEmbed(id: box.id)!.text, words);
      await key(tester, LogicalKeyboardKey.keyZ, control: true);
      expect(core.listEmbeds(), isEmpty);
      expect(core.canUndo(), isFalse);
    });
  }

  testWidgets('text dropped on a text box joins its end, also while typing in another box', (tester) async {
    await openCanvas(tester);
    await drop(tester, [_Item.text('first')], point: const Offset(300, 300));
    await drop(tester, [_Item.text('other')], point: const Offset(300, 600));
    final boxes = {for (final item in core.listEmbeds()) core.textEmbed(id: item.id)!.text: item.id};
    final first = boxes['first']!;
    List<double> rectOf() => core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero)
        .pinnedEmbeds.firstWhere((box) => box.id == first).rect;
    final before = rectOf();
    await drop(tester, [_Item.text('second\nthird')], point: const Offset(305, 305));
    expect(core.listEmbeds(), hasLength(2));
    expect(core.textEmbed(id: first)!.text, 'first\nsecond\nthird');
    final after = rectOf();
    expect(after.sublist(0, 2), before.sublist(0, 2));
    expect(after[3], greaterThan(before[3]));
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(core.textEmbed(id: first)!.text, 'first');
    await press(tester, const Offset(310, 610), times: 2);
    await frames(tester);
    expect(find.byType(EditableText), findsOneWidget);
    await drop(tester, [_Item.text('more')], point: const Offset(305, 305));
    expect(core.textEmbed(id: first)!.text, 'first\nmore');
    expect(core.textEmbed(id: boxes['other']!)!.text, 'other');
  });

  testWidgets('text dropped on a floating text box joins its end, or the caret while typing in it', (tester) async {
    await openCanvas(tester);
    final id = addText('first', at: const Offset(500, 350));
    expect(core.floatEmbed(id: id), isTrue);
    coreChanged(tester);
    await frames(tester);
    final box = find.byKey(ValueKey('floating-picture-$id'));
    final region = find.descendant(of: box, matching: find.byType(DropRegion));
    expect(region.hitTestable(), findsOneWidget);
    await drop(tester, [_Item.text('second')], point: const Offset(5, 5), on: region);
    expect(core.listEmbeds(), hasLength(1));
    expect(core.textEmbed(id: id)!.text, 'first\nsecond');
    await press(tester, tester.getTopLeft(box) + const Offset(6, 15), times: 2);
    expect(find.byType(EditableText), findsOneWidget);
    final typing = find.byType(DropRegion).last;
    expect(typing.hitTestable(), findsOneWidget);
    await drop(tester, [_Item.text('new ')], point: const Offset(5, 5), on: typing);
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.textEmbed(id: id)!.text, 'new first\nsecond');
  });

  for (final width in [375, 820, 1280]) {
    testWidgets('assistant accepts a multi-image drop and file selection without canvas edits at $width', (tester) async {
      await openCanvas(tester, size: Size(width.toDouble(), 800));
      await tester.tap(find.byTooltip('Assistant'));
      await frames(tester);
      final region = find.byType(DropRegion).last;
      final draft = find.byKey(const ValueKey('assistant-draft'));
      final point = tester.getCenter(draft);
      expect(tester.hitTestOnBinding(point).path.map((e) => e.target), contains(tester.renderObject(region)));
      final items = [_file(_image), _file('test/fixtures/embeds/intake/corners.jpg')];
      final event = _event(point - tester.getTopLeft(region), items);
      final drop = tester.widget<DropRegion>(region);
      final text = _event(event.position.local, [_Item.text('ignored')]);
      expect(await drop.onDropOver(DropOverEvent(session: text.session, position: text.position)), DropOperation.none);
      expect(await drop.onDropOver(DropOverEvent(session: event.session, position: event.position)), DropOperation.copy);
      expect(items.every((item) => item.reads == 0), isTrue);
      await tester.runAsync(() async => drop.onPerformDrop(event));
      await pumpUntil(tester, () => find.byType(InputChip).evaluate().length == 2);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/file_selector'), (call) async {
        expect(call.arguments['multiple'], isTrue);
        return [File(_image).absolute.path, File(_image).absolute.path];
      });
      await tester.runAsync(() => tester.tap(find.byTooltip('Attach images')));
      await pumpUntil(tester, () => find.byType(InputChip).evaluate().length == 4);
      await frames(tester);
      expect(find.byTooltip('Remove Image 4').hitTestable(), findsOneWidget);
      expect(find.byTooltip('Skills').hitTestable(), findsOneWidget);
      expect(find.byTooltip('Pick from canvas').hitTestable(), findsOneWidget);
      await settle(tester);
      await keep(tester, '$width-images');
      await tester.tap(find.byTooltip('Inspect context'));
      await frames(tester);
      expect(find.text('Context (4)'), findsOneWidget);
      expect(find.textContaining('fixtures'), findsNothing);
      expect(core.listEmbeds(), isEmpty);
      expect(core.canUndo(), isFalse);
    });
  }

  testWidgets('pinned image drop tracks projected size and rejects points beyond it', (tester) async {
    await openCanvas(tester, size: const Size(1280, 800));
    await tester.tap(find.byTooltip('Assistant'));
    await frames(tester);
    await tester.drag(find.text('Assistant'), const Offset(-120, 55));
    await frames(tester);
    await tester.tap(find.byTooltip('Pin to canvas'));
    await frames(tester);
    final region = find.byType(DropRegion).last;
    final before = tester.getRect(region);
    core.zoomAt(x: before.left, y: before.top, factor: .75);
    coreChanged(tester);
    await frames(tester);
    final shown = tester.getRect(region);
    expect(shown.width, closeTo(before.width * .75, .01));
    final drop = tester.widget<DropRegion>(region);
    final item = _file(_image);
    final outside = _event(Offset(shown.width + 10, 80), [item]);
    await drop.onPerformDrop(outside);
    expect(item.reads, 0);
    final event = _event(tester.getCenter(find.byKey(const ValueKey('assistant-draft'))) - shown.topLeft, [item]);
    await tester.runAsync(() async => drop.onPerformDrop(event));
    await pumpUntilFound(tester, find.byTooltip('Remove Image 1'));
    expect(core.listEmbeds(), isEmpty);
  });

  testWidgets('file drop never reads the path as text', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('canvelis/clipboard'),
      (_) async => true,
    );
    await openCanvas(tester);
    debugDefaultTargetPlatformOverride = null;
    final path = _Item.text('file://server/a.png');
    final file = _Item(Uri.parse('file://server/a.png'));
    await drop(tester, [path, file]);
    expect(path.reads, 0);
    expect(file.reads, 1);
    expect(core.listEmbeds(), isEmpty);
  });

  testWidgets('oversized text drop adds nothing', (tester) async {
    await openCanvas(tester);
    await drop(tester, [_Item.text('x' * (mostTypedLetters + 1))]);
    expect(find.textContaining('text box is full'), findsOneWidget);
    expect(core.canUndo(), isFalse);
    expect(core.listEmbeds(), isEmpty);
  });

  testWidgets('drop in editor inserts at caret', (tester) async {
    await openCanvas(tester);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, _point);
    await type(tester, 'ab');
    final controller = tester.widget<TextField>(field).controller!;
    controller.selection = const TextSelection.collapsed(offset: 1);
    final point = tester.getCenter(field);
    expect(
      tester.hitTestOnBinding(point).path.map((entry) => entry.target),
      contains(tester.renderObject(find.byType(DropRegion))),
    );
    await drop(tester, [_Item.text(words)], point: point);
    expect(controller.text, 'a${words}b');
    expect(controller.selection.extentOffset, words.length + 1);
    await key(tester, LogicalKeyboardKey.escape);
    expect(core.listEmbeds(), hasLength(1));
  });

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
