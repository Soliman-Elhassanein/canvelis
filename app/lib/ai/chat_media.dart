import 'dart:convert';
import 'dart:typed_data';

import 'chat.dart';
import 'service.dart';

typedef ChatAttachment = ({String label, Uint8List? image, String? text});
typedef MediaValidation = Future<bool> Function(bool Function() active, void Function() handoff);

final class ChatMedia {
  static const maxImageBytes = 4 << 20;
  static const maxTotalBytes = 8 << 20;

  static int imageReserve(int width, int height) => 256 + (width * height + 511) ~/ 512;

  ChatMedia(Iterable<ChatAttachment> items, this._validate) {
    var textBytes = 0;
    var imageBytes = 0;
    var images = 0;
    var excerpts = 0;
    for (final item in items) {
      final label = item.label;
      final text = item.text;
      final png = item.image;
      if ((png == null) == (text == null) ||
          label.length > 320 ||
          label.trim().isEmpty ||
          label.contains(RegExp(r'[:/\\\x00-\x1f\u202a-\u202e\u2066-\u2069]'))) {
        throw AiFault.referenceChanged;
      }
      if (text != null) {
        if (++excerpts > 8 || text.length > 16384) throw AiFault.referenceLimit;
        if (text.trim().isEmpty || excerptSensitive(text)) throw AiFault.referenceChanged;
      }
      final literal = text == null ? label : '$label\n$text';
      final encoded = utf8.encode(literal);
      if (utf8.decode(encoded) != literal) throw AiFault.referenceChanged;
      textBytes += encoded.length;
      if (textBytes > 16384) throw AiFault.referenceLimit;
      String? pixels;
      if (png != null) {
        imageBytes += png.length;
        if (++images > 20 || png.length > maxImageBytes || imageBytes > maxTotalBytes) throw AiFault.referenceLimit;
        pixels = _pixels(png);
        _encodedBytes += pixels.length;
      }
      _items.add((literal, pixels));
    }
    if (_items.isEmpty) throw AiFault.referenceChanged;
  }

  static final _sensitive = RegExp(
    r'''[\x00\\]|\b(?:asset|file|canvelis|data):|[A-Za-z][A-Za-z0-9+.\-]*://|(?:^|\s)(?:/|\.{1,2}/|(?:[A-Za-z]:[\\/]|[A-Za-z]:[A-Za-z0-9]))\S*|(?:^|\s)~(?:[A-Za-z][A-Za-z0-9._\-]*)?/\S*|(?:^|\s)(?=\S*/\S*)\S*\.\w|(?:^|\s)\S*//\S*|(?:^|\s)(?=\S*[A-Za-z]{3,}/)(?=\S*/[A-Za-z]{3,})\S*''',
    caseSensitive: false,
  );

  static bool excerptSensitive(String text) => text.contains(_sensitive);

  bool get imagesOnly => _items.every((item) => item.$2 != null);

  final MediaValidation _validate;
  final _items = <(String, String?)>[];
  int _encodedBytes = 0;
  int _reserve = 0;
  int get encodedBytes => _encodedBytes;
  int get reserve => _reserve;

  String _pixels(Uint8List png) {
    final data = ByteData.sublistView(png);
    if (png.length < 57 || data.getUint64(0) != 0x89504e470d0a1a0a ||
        data.getUint32(8) != 13 || data.getUint32(12) != 0x49484452) {
      throw AiFault.referenceChanged;
    }
    final width = data.getUint32(16);
    final height = data.getUint32(20);
    if (width == 0 || height == 0 || width > 4096 || height > 4096) throw AiFault.referenceLimit;
    _reserve += imageReserve(width, height);
    if (_reserve >= ChatRequest.inputBytes) throw AiFault.referenceLimit;
    final clean = BytesBuilder(copy: false)..add(Uint8List.sublistView(png, 0, 33));
    var offset = 33;
    var hasPixels = false;
    var chunks = 0;
    while (offset + 12 <= png.length) {
      if (++chunks > 4096) throw AiFault.referenceLimit;
      final length = data.getUint32(offset);
      final kind = data.getUint32(offset + 4);
      final end = offset + length + 12;
      if (end > png.length) throw AiFault.referenceChanged;
      if (kind == 0x49444154 && length > 0) hasPixels = true;
      if (const {0x504c5445, 0x74524e53, 0x49444154, 0x49454e44}.contains(kind)) {
        clean.add(Uint8List.sublistView(png, offset, end));
      } else if ((kind & 0x20000000) == 0 || kind == 0x6163544c) {
        throw AiFault.referenceChanged;
      }
      if (kind == 0x49454e44) {
        if (!hasPixels || length != 0 || end != png.length) throw AiFault.referenceChanged;
        return base64Encode(clean.takeBytes());
      }
      offset = end;
    }
    throw AiFault.referenceChanged;
  }

  List<Map<String, Object>> content(String question, bool claude) => [
    {'type': 'text', 'text': question},
    for (final (literal, pixels) in _items) ...[
      {'type': 'text', 'text': literal},
      if (pixels != null)
        if (claude)
          {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': pixels}}
        else
          {'type': 'image_url', 'image_url': {'url': 'data:image/png;base64,$pixels'}},
    ],
  ];

  Future<void> handoff(bool Function() active, void Function() send) async {
    var pending = true;
    var delivered = false;
    bool current() => pending && !delivered && active();
    try {
      if (!current()) throw AiFault.referenceChanged;
      final ok = await _validate(current, () {
        if (!current()) return;
        delivered = true;
        send();
      });
      if (!ok || !delivered) throw AiFault.referenceChanged;
    } finally {
      pending = false;
    }
  }
}
