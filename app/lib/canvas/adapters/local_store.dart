import 'dart:math' as math;
import 'dart:typed_data';

import '../../src/rust/api.dart' as core;
import '../app/ports.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

/// The single saved canvas: where it lives and how it is read and written safely.
class LocalStore implements CanvasStore {
  LocalStore({String? directory, this.canvasId}) : directory = directory ?? platform.dataDirectory();

  /// Null on platforms without a known data directory: the canvas stays in memory only.
  final String? directory;

  bool get supported => directory != null;

  String? get path => directory == null ? null : '$directory/canvas.cnvl';

  /// The id saved with the canvas; a new one is made on the first save when none is known.
  Uint8List? canvasId;

  static Uint8List newCanvasId() {
    final random = math.Random.secure();
    return Uint8List.fromList(List.generate(16, (_) => random.nextInt(256)));
  }

  /// The saved bytes, or null when no canvas exists yet on this platform.
  Future<Uint8List?> read() {
    final path = this.path;
    if (path == null) return Future.value();
    return platform.readFile(path);
  }

  /// Opens [bytes], read from this store, as the canvas and keeps their id for later saves.
  Future<void> open(Uint8List bytes) async {
    canvasId = await core.openDocument(bytes: bytes);
  }

  @override
  Future<void> save() async {
    final id = canvasId ??= newCanvasId();
    final saved = await core.saveCanvas(target: core.pathTarget(path: path!), canvasId: id);
    if (saved.status != core.SaveStatus.saved) {
      throw StateError(saved.message ?? saved.status.name);
    }
  }

  Future<void> write(Uint8List bytes) {
    final path = this.path;
    if (path == null) {
      throw UnsupportedError('local canvas files are not supported on this platform');
    }
    return platform.writeFile(path, bytes);
  }
}
