import 'dart:math' as math;
import 'dart:typed_data';

import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

class LocalStore {
  LocalStore({String? directory}) : directory = directory ?? platform.dataDirectory();

  final String? directory;

  String? get path => directory == null ? null : '$directory/canvas.cnvl';

  static Uint8List newCanvasId() {
    final random = math.Random.secure();
    return Uint8List.fromList(List.generate(16, (_) => random.nextInt(256)));
  }

  Future<Uint8List?> read() {
    final path = this.path;
    if (path == null) return Future.value();
    return platform.readFile(path);
  }

  Future<void> write(Uint8List bytes) {
    final path = this.path;
    if (path == null) {
      throw UnsupportedError('local canvas files are not supported on this platform');
    }
    return platform.writeFile(path, bytes);
  }
}
