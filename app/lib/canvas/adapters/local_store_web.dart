import 'dart:typed_data';

bool get isLinuxCanvasFileSupported => false;

Future<void> ensureParentDirectory(String path) async {}

void useAppDirectories({required String? data, required String? cache}) {}

String? dataDirectory() => null;

String? cacheDirectory() => null;

Future<Uint8List?> readFile(String path) async => null;

Future<void> writeFile(String path, Uint8List bytes) async {
  throw UnsupportedError('local canvas files are not available on the web');
}

Future<void> moveCorruptAside(String path) async {}
