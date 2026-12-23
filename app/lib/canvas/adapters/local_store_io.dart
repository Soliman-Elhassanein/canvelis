import 'dart:io';
import 'dart:typed_data';

bool get isLinuxCanvasFileSupported => Platform.isLinux;

Future<void> ensureParentDirectory(String path) async {
  final parent = File(path).parent;
  if (!await parent.exists()) {
    await parent.create(recursive: true);
  }
}

String? _appData;
String? _appCache;

void useAppDirectories({required String? data, required String? cache}) {
  _appData = data;
  _appCache = cache;
}

String? dataDirectory() {
  if (_appData != null) return _appData;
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
  if (_appCache != null) return _appCache;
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
