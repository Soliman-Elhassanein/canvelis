import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_clipboard.dart';
import 'package:canvelis/embeds/image_intake.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:super_clipboard/super_clipboard.dart';
import 'package:super_native_extensions/raw_clipboard.dart'
    show DataRepresentationSimple;

import '../support/fake_engine.dart';

class _Progress extends Fake implements ReadProgress {}

class _ImageFile extends Fake implements DataReaderFile {
  _ImageFile(this.bytes, {this.fileSize});

  final Uint8List bytes;
  bool streamed = false;

  @override
  final int? fileSize;

  @override
  Stream<Uint8List> getStream() async* {
    streamed = true;
    yield bytes;
  }
}

class _ClipboardItem extends Fake implements ClipboardDataReader {
  _ClipboardItem({this.token, this.image, this.text, this.files});

  final String? text;
  final String? files;

  final Uint8List? token;
  final _ImageFile? image;

  @override
  bool canProvide(DataFormat format) =>
      (format is ValueFormat<Uint8List> && files != null &&
          format.codec.decodingFormats.contains('x-special/gnome-copied-files')) ||
      (format == Formats.plainText && text != null) ||
      (format == Formats.png && image != null) ||
      (format is CustomValueFormat<Uint8List> && token != null);

  @override
  Future<T?> readValue<T extends Object>(ValueFormat<T> format) async =>
      identical(format, Formats.plainText)
      ? text as T?
      : files != null && canProvide(format)
      ? utf8.encode(files!) as T
      : token is T && canProvide(format)
      ? token as T
      : null;

  @override
  ReadProgress? getFile(
    FileFormat? format,
    AsyncValueChanged<DataReaderFile> onFile, {
    ValueChanged<Object>? onError,
    bool allowVirtualFiles = true,
    bool synthesizeFilesFromURIs = true,
  }) {
    expect(allowVirtualFiles, isFalse);
    expect(synthesizeFilesFromURIs, isFalse);
    final file = image;
    if (file == null || format != Formats.png) return null;
    scheduleMicrotask(() => onFile(file));
    return _Progress();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
  });

  test('GNOME file copies replace an older canvas selection', () async {
    final item = _ClipboardItem(files: 'copy\nfile:///tmp/a%20b.png\nfile:///tmp/c.jpg');
    final clipboard = EmbedClipboard(
      findFormats: () async => ['x-special/gnome-copied-files'],
      read: () async => ClipboardReader([item]),
      write: (_) async {},
    );
    await clipboard.copied();
    expect(await clipboard.canPaste(internal: false), isTrue);
    final files = await clipboard.readPaste(internal: true);
    expect(files!.cast<ImagePath>().map((file) => file.path), ['/tmp/a b.png', '/tmp/c.jpg']);
  });

  test('area copy writes only PNG, preserving the clipboard on cancellation or failure', () async {
    final previous = Uint8List.fromList([9]);
    var held = previous;
    var fail = true;
    final clipboard = EmbedClipboard(
      findFormats: () async => ['image/png'],
      read: () async => ClipboardReader([_ClipboardItem(image: _ImageFile(held))]),
      write: (items) async {
        final data = await items.single.data.single;
        final representation = data.representations.single as DataRepresentationSimple;
        expect(representation.format, 'image/png');
        if (fail) throw StateError('busy');
        held = representation.data as Uint8List;
      },
    );
    final png = File('test/fixtures/embeds/intake/device.png').readAsBytesSync();
    await clipboard.copyPng(png, () => false);
    await expectLater(clipboard.copyPng(png, () => true), throwsStateError);
    await expectLater(clipboard.copyPng(Uint8List(0), () => true), throwsArgumentError);
    expect(held, same(previous));
    fail = false;
    await clipboard.copyPng(png, () => true);
    expect(held, orderedEquals(png));
    expect((await clipboard.readPaste(internal: true))!.single, isA<ImageBytes>());
  });

  group('Android picture without text', () {
    late _ImageFile file;
    late EmbedClipboard clipboard;

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      file = _ImageFile(Uint8List.fromList([1]));
      clipboard = EmbedClipboard(
        findFormats: () async => [],
        read: () async => ClipboardReader([_ClipboardItem(image: file)]),
        write: (_) async {},
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async =>
                call.method == 'Clipboard.hasStrings' ? {'value': false} : null,
          );
    });

    test('offers Paste without streaming the picture', () async {
      expect(await clipboard.canPaste(internal: false), isTrue);
      expect(file.streamed, isFalse);
    });

    test('canvas paste reads the picture', () async {
      final intake = ImageIntake(
        controller: CanvasController(FakeEngine()),
        alive: () => true,
        toast: (_, {actionLabel, onAction, duration, progress = false}) {},
        announce: (_) {},
        imageCount: () => 0,
        hideProgress: () {},
        added: (_) {},
        pasteText: (_, _) {},
        pastedHere: (prepare: () {}, done: () {}),
        busyChanged: () {},
      )..external = true;
      expect(intake.acceptsImageDrops, isFalse);
      final images = await clipboard.readPaste(
        internal: false,
        images: intake.acceptsImages,
      );
      expect(images, [isA<ImageBytes>()]);
      expect(file.streamed, isTrue);
    });
  });

  test('menu discovery only asks which formats the owner offers', () async {
    final file = _ImageFile(Uint8List.fromList([1]));
    var probes = 0;
    var payloadReads = 0;
    final clipboard = EmbedClipboard(
      findFormats: () async {
        probes++;
        return ['image/png'];
      },
      read: () async {
        payloadReads++;
        return ClipboardReader([_ClipboardItem(image: file)]);
      },
      write: (_) async {},
    );

    expect(await clipboard.canPaste(internal: false), isTrue);
    expect(probes, 1);
    expect(payloadReads, 0);
    expect(file.streamed, isFalse);

    final images = await clipboard.readPaste(internal: false);
    expect(images!.single, isA<ImageBytes>());
    expect(payloadReads, 1);
    expect(file.streamed, isTrue);
  });

  test('a rejected clipboard write does not block the next copy', () async {
    var attempts = 0;
    final clipboard = EmbedClipboard(
      findFormats: () async => [],
      read: () async => null,
      write: (_) async {
        if (++attempts == 1) throw PlatformException(code: 'unavailable');
      },
    );

    await clipboard.copied();
    expect(await clipboard.readPaste(internal: true), isNull);
    await clipboard.copied();
    expect(attempts, 2);
  });

  test('page Markdown and transfer token must come from the same clipboard item', () async {
    const words = 'Caption\n![photo](asset:1)';
    final token = Uint8List.fromList([1, 2, 3]);
    var current = ClipboardReader([_ClipboardItem(text: words, token: token)]);
    final clipboard = EmbedClipboard(
      findFormats: () async => [],
      read: () async => current,
      write: (items) async {
        final data = items.single.data;
        expect(data, hasLength(2));
        final marker = (await data.last).representations.single as DataRepresentationSimple;
        expect(marker.format, 'application/x-private;appId=com.canvelis.page-images');
        expect(marker.data, orderedEquals(token));
      },
    );
    expect(await clipboard.isEmpty(), isFalse);
    await clipboard.writePageText(words, token);
    final copied = (await clipboard.readPageText())!;
    expect(copied.$1, words);
    expect(copied.$2, orderedEquals(token));
    current = ClipboardReader([_ClipboardItem(text: words), _ClipboardItem(token: token)]);
    expect(await clipboard.readPageText(), isNull);
    current = ClipboardReader([_ClipboardItem(token: token), _ClipboardItem(text: words)]);
    expect(await clipboard.readPageText(), isNull);
    current = ClipboardReader([_ClipboardItem(image: _ImageFile(Uint8List(1)))]);
    expect(await clipboard.isEmpty(), isFalse);
    current = ClipboardReader([]);
    expect(await clipboard.isEmpty(), isTrue);
  });

  test('Copy writes only a random token and the latest copy wins', () async {
    Uint8List? token;
    final previousImage = _ImageFile(Uint8List.fromList([1]));
    final laterImage = _ImageFile(Uint8List.fromList([2]));
    ClipboardReader current = ClipboardReader([
      _ClipboardItem(image: previousImage),
    ]);
    final clipboard = EmbedClipboard(
      findFormats: () async => [],
      read: () async => current,
      write: (items) async {
        final data = await items.single.data.single;
        final representation = data.representations.single;
        expect(
          representation.format,
          'application/x-private;appId=com.canvelis.clipboard-token',
        );
        final next =
            (representation as DataRepresentationSimple).data as Uint8List;
        expect(next, hasLength(16));
        if (token != null) expect(next, isNot(orderedEquals(token!)));
        token = next;
        current = ClipboardReader([_ClipboardItem(token: token)]);
      },
    );

    await clipboard.copied();
    expect(await clipboard.readPaste(internal: true), isNull);
    expect(previousImage.streamed, isFalse);
    await clipboard.copied();

    final pasted = <String>[];
    current = ClipboardReader([_ClipboardItem(text: 'later')]);
    await clipboard.readPaste(internal: true, onText: pasted.add);
    expect(pasted, ['later']);
    current = ClipboardReader([
      _ClipboardItem(image: laterImage, text: 'caption'),
    ]);
    final images = await clipboard.readPaste(
      internal: true,
      onText: pasted.add,
    );
    expect(pasted, ['later']);
    expect((images!.single as ImageBytes).bytes, [2]);
  });

  test(
    'empty data falls back and oversize data stops before streaming',
    () async {
      var file = _ImageFile(Uint8List(0));
      final clipboard = EmbedClipboard(
        findFormats: () async => ['image/png'],
        read: () async => ClipboardReader([_ClipboardItem(image: file)]),
        write: (_) async {},
      );

      expect(await clipboard.readPaste(internal: true), isNull);
      file = _ImageFile(Uint8List(0), fileSize: (50 << 20) + 1);
      final images = await clipboard.readPaste(internal: true);
      expect(
        (images!.single as RejectedImage).reason,
        core.SkipReason.tooLarge,
      );
      expect(file.streamed, isFalse);
    },
  );

  test(
    'pasted PNG bytes use the shared sanitizer and add at the given point',
    () async {
      await RustLib.init();
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.FrameOut frame() =>
          core.frame(width: 1100, height: 800, frameIntervalUs: BigInt.zero);
      frame();
      final original = await File(
        'test/fixtures/embeds/intake/device.png',
      ).readAsBytes();
      expect(latin1.decode(original), contains('CNVL'));
      final file = _ImageFile(original);
      final clipboard = EmbedClipboard(
        findFormats: () async => ['image/png'],
        read: () async => ClipboardReader([_ClipboardItem(image: file)]),
        write: (_) async {},
      );
      await AddImages(at: (300, 400)).runTransfer(
        () async => await clipboard.readPaste(internal: false) ?? [],
      );

      final rect = frame().pinnedEmbeds.single.rect;
      expect(rect[0] + rect[2] / 2, closeTo(300, .01));
      expect(rect[1] + rect[3] / 2, closeTo(400, .01));
      final stored = core.imageAssetBytes(
        assetId: core.listEmbeds().single.assetId,
      );
      expect(latin1.decode(stored!), isNot(contains('CNVL')));
      core.undo();
      expect(core.listEmbeds(), isEmpty);
    },
  );

  test('non-Linux platforms skip the Linux discovery bridge', () async {
    const channel = MethodChannel('canvelis/clipboard');
    var calls = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async {
      calls++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    for (final platform in [
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(await EmbedClipboard.systemAvailable(), isTrue);
    }
    expect(calls, 0);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(await EmbedClipboard.systemAvailable(), isTrue);
    expect(calls, 1);
  });
}
