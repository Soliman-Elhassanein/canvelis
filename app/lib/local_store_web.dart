import 'dart:typed_data';

String? dataDirectory() => null;

Future<Uint8List?> readFile(String path) async => null;

Future<void> writeFile(String path, Uint8List bytes) async {
  throw UnsupportedError('local canvas files are not available on the web');
}
