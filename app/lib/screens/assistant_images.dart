import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../embeds/add_images.dart';
import '../embeds/embed_clipboard.dart';

const imageLimitMessage = 'Attach up to 20 images. Remove an image to add another.';
const _large = 'Image too large. Choose a smaller image.';
const _unsupported = 'Could not read this image. Choose a PNG or JPEG.';

String? assistantImageLimit(Iterable<Uint8List> existing, Uint8List png) {
  if (existing.length >= AddImages.maxImages) return imageLimitMessage;
  var available = 100 << 20;
  for (final bytes in existing.followedBy([png])) {
    if (bytes.length < 24 || ByteData.sublistView(bytes).getUint64(0) != 0x89504e470d0a1a0a) return _unsupported;
    final header = ByteData.sublistView(bytes);
    final w = header.getUint32(16);
    final h = header.getUint32(20);
    if (w == 0 ||
        h == 0 ||
        w > AddImages.maxStoredSide ||
        h > AddImages.maxStoredSide ||
        bytes.length > EmbedClipboard.maxImageBytes) {
      return _large;
    }
    available -= bytes.length + w * h * 4;
    if (available < 0) return 'Images exceed 100 MB. Remove an image or choose a smaller one.';
  }
  return null;
}

Future<Uint8List> _read(ImageInput input, Future<void>? cancelled, void Function() check) async {
  if (input is ImageBytes) return input.bytes;
  if (input is! ImagePath) throw const FormatException(_unsupported);
  final file = File(input.path);
  if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file) {
    throw const FormatException(_unsupported);
  }
  check();
  if (await file.length() > EmbedClipboard.maxImageBytes) throw const FormatException(_large);
  check();
  final bytes = BytesBuilder(copy: false);
  final chunks = StreamIterator(file.openRead());
  unawaited(cancelled?.then<void>((_) async => await chunks.cancel()).catchError((Object _) {}));
  try {
    while (await chunks.moveNext()) {
      final chunk = chunks.current;
      if (bytes.length + chunk.length > EmbedClipboard.maxImageBytes) throw const FormatException(_large);
      bytes.add(chunk);
    }
  } finally {
    await chunks.cancel();
  }
  return bytes.takeBytes();
}

Future<Uint8List> assistantPng(ImageInput input, {Future<void>? cancelled}) async {
  var stopped = false;
  unawaited(cancelled?.then<void>((_) {
    stopped = true;
  }));
  void check() {
    if (stopped) throw const FormatException(_unsupported);
  }

  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? image;
  try {
    final bytes = await _read(input, cancelled, check);
    check();
    if (bytes.length > EmbedClipboard.maxImageBytes) throw const FormatException(_large);
    if (bytes.length < 8 ||
        !(ByteData.sublistView(bytes).getUint64(0) == 0x89504e470d0a1a0a ||
            bytes[0] == 255 && bytes[1] == 216 && bytes[2] == 255)) {
      throw const FormatException(_unsupported);
    }
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    check();
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    check();
    if (descriptor.width * descriptor.height > 100_000_000) throw const FormatException(_large);
    final scale = math.min(1.0, AddImages.maxStoredSide / math.max(descriptor.width, descriptor.height));
    codec = await descriptor.instantiateCodec(
      targetWidth: math.max(1, (descriptor.width * scale).round()),
      targetHeight: math.max(1, (descriptor.height * scale).round()),
    );
    check();
    if (codec.frameCount != 1) throw const FormatException(_unsupported);
    image = (await codec.getNextFrame()).image;
    check();
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    check();
    if (png == null) throw const FormatException(_unsupported);
    return Uint8List.sublistView(png);
  } on FormatException {
    rethrow;
  } catch (_) {
    throw const FormatException(_unsupported);
  } finally {
    image?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}
