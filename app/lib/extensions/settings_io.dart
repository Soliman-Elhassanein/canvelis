import 'dart:io';
import 'dart:typed_data';

import 'json_size.dart';

export '../canvas/adapters/local_store_io.dart' hide readFile;

Future<Uint8List?> readFile(String path) async {
  try {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in File(path).openRead(0, extensionFileLimit + 1)) {
      bytes.add(chunk);
      if (bytes.length > extensionFileLimit) throw const FormatException('Extension settings are too large.');
    }
    return bytes.takeBytes();
  } on PathNotFoundException {
    return null;
  }
}
