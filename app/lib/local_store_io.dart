import 'dart:io';
import 'dart:typed_data';

bool get isLinuxCanvasFileSupported => Platform.isLinux;

Future<void> ensureParentDirectory(String path) async {
  final parent = File(path).parent;
  if (!await parent.exists()) {
    await parent.create(recursive: true);
  }
}

/// Where the saved canvas lives. Android and iOS stay unsupported this slice;
/// their app-data directories arrive with the platform pass.
String? dataDirectory() {
  final environment = Platform.environment;
  if (Platform.isAndroid || Platform.isIOS) return null;
  if (Platform.isLinux) {
    final home = environment['HOME'];
    final data = environment['XDG_DATA_HOME'] ?? (home == null ? null : '$home/.local/share');
    return data == null ? null : '$data/canvelis';
  }
  if (Platform.isMacOS) {
    return environment['HOME'] == null ? null : '${environment['HOME']}/Library/Application Support/Canvelis';
  }
  if (Platform.isWindows) {
    final appData = environment['APPDATA'];
    return appData == null ? null : '$appData\\Canvelis';
  }
  return null;
}

String? cacheDirectory() {
  final environment = Platform.environment;
  if (Platform.isLinux) {
    final home = environment['HOME'];
    final cache = environment['XDG_CACHE_HOME'] ?? (home == null ? null : '$home/.cache');
    return cache == null ? null : '$cache/canvelis';
  }
  return dataDirectory();
}

Future<Uint8List?> readFile(String path) async {
  try {
    return await File(path).readAsBytes();
  } on PathNotFoundException {
    return null;
  }
}

/// Writes the canvas so an interrupted save leaves the previous complete file:
/// a sibling temporary is written and flushed, then renamed over the canvas.
Future<void> writeFile(String path, Uint8List bytes) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  final temporary = File('$path.tmp');
  await temporary.writeAsBytes(bytes, flush: true);
  await temporary.rename(path);
}

Future<void> moveCorruptAside(String path) async {
  final file = File(path);
  if (!file.existsSync()) return;
  for (var n = 1; ; n++) {
    final dest = n == 1 ? '$path.corrupt' : '$path.corrupt.$n';
    if (FileSystemEntity.typeSync(dest, followLinks: false) == FileSystemEntityType.notFound) {
      await file.rename(dest);
      return;
    }
  }
}
