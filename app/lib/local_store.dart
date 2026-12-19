import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'src/rust/api.dart' as core;

/// The single saved canvas: where it lives and how it is read and written safely.
class LocalStore {
  LocalStore({String? directory}) : directory = directory ?? platform.dataDirectory();

  /// Null on platforms without a known data directory: the canvas stays in memory only.
  final String? directory;

  bool get supported => directory != null;

  String? get path => directory == null ? null : '$directory/canvas.cnvl';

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

  Future<void> save(Uint8List id) async {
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

typedef CanvasWriter = Future<void> Function(Uint8List canvasId);

/// Saves the canvas a second after the last edit, one save at a time. Edits that land
/// while a save is running go into the next save; a failed save stays dirty and is
/// retried on the next edit.
class Autosave {
  Autosave(LocalStore this.store, {Uint8List? canvasId, this.onFailure})
    : _id = canvasId,
      _supported = store.supported,
      _writer = store.save;

  Autosave.custom({
    required this._writer,
    this._supported = true,
    Uint8List? canvasId,
    this.onFailure,
  }) : store = null,
       _id = canvasId;

  static const _delay = Duration(seconds: 1);

  final LocalStore? store;
  final bool _supported;
  final CanvasWriter _writer;
  final void Function(Object error)? onFailure;
  Uint8List? _id;
  Timer? _timer;
  bool _dirty = false;
  Future<void>? _saving;

  bool get dirty => _dirty;

  /// A completed edit or view change happened.
  void edited() {
    if (!_supported) return;
    _dirty = true;
    _timer?.cancel();
    _timer = Timer(_delay, () {
      _timer = null;
      _save();
    });
  }

  /// Saves pending edits now, before the app goes away.
  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    if (!_supported) return Future.value();
    return _save();
  }

  Future<void> _save() {
    final active = _saving;
    if (active != null) return active;
    if (!_dirty) return Future.value();
    final running = _run().whenComplete(() => _saving = null);
    _saving = running;
    return running;
  }

  Future<void> _run() async {
    while (_dirty) {
      _dirty = false;
      try {
        final id = _id ??= LocalStore.newCanvasId();
        await _writer(id);
      } catch (error) {
        _dirty = true;
        onFailure?.call(error);
        return;
      }
    }
  }
}
