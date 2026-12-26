import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../src/rust/api.dart' as core;
import '../../src/rust/canvas_file.dart';
import '../../src/rust/preview.dart' show PreviewOut;
import '../app/autosave.dart';
import '../app/ports.dart';
import 'failure_log.dart';
import 'local_store.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

enum CanvasOpenResult { opened, notFound, unreadable }

class CanvasSaveException implements Exception {
  const CanvasSaveException(this.status, [this.message]);

  final core.SaveStatus status;
  final String? message;

  @override
  String toString() =>
      message == null ? 'CanvasSaveException(${status.name})' : 'CanvasSaveException(${status.name}: $message)';
}

class FileStore implements CanvasStore {
  FileStore({String? journalDirectory, this.onSaveOutcome, this.onSaveFailure, this.onCopied})
    : _journalDirectory = journalDirectory ?? _defaultJournalDirectory();

  final String? _journalDirectory;
  final void Function()? onCopied;
  bool _copyRequested = false;
  final void Function(core.SaveStatus status)? onSaveOutcome;
  final void Function(Object error, StackTrace stack)? onSaveFailure;

  Autosave? _autosave;
  CanvasHandle? _handle;
  String? _path;
  String? _pendingCreatePath;
  bool _createParentDirectory = false;
  Uint8List? _canvasId;
  core.SaveStatus? _lastOutcome;

  Autosave? get autosave => _autosave;
  String? get path => _path;
  Uint8List? get canvasId => _canvasId;
  bool get copyRequested => _copyRequested;
  bool get hasUnsavedChanges => _autosave?.dirty ?? false;

  static String? _defaultJournalDirectory() {
    if (!platform.isLinuxCanvasFileSupported) return null;
    final dataDir = platform.dataDirectory();
    return dataDir == null ? null : '$dataDir/journal';
  }

  Future<List<String>> recover() async {
    if (!platform.isLinuxCanvasFileSupported) return const [];
    final journalDir = _journalDirectory;
    if (journalDir == null) return const [];
    return core.canvasFileRecover(journalDir: journalDir);
  }

  void _requireSaved() {
    if (!hasUnsavedChanges) return;
    throw CanvasSaveException(
      _lastOutcome ?? core.SaveStatus.failed,
      'unsaved changes could not be saved',
    );
  }

  Future<CanvasOpenResult> openPath(String path) async {
    await flush();
    _requireSaved();
    if (!platform.isLinuxCanvasFileSupported) {
      return _openFallback(path);
    }
    await recover();
    final opened = await core.canvasFileOpen(path: path);
    switch (opened.status) {
      case core.OpenStatus.notFound:
        return CanvasOpenResult.notFound;
      case core.OpenStatus.denied:
      case core.OpenStatus.other:
        logFailure('Reading canvas failed; keeping file untouched', (opened.status, opened.message));
        return CanvasOpenResult.unreadable;
      case core.OpenStatus.ok:
        break;
    }
    return _openDocument(opened.bytes, path: opened.handle!.path, handle: opened.handle);
  }

  Future<CanvasOpenResult> _openFallback(String path) async {
    final Uint8List? saved;
    try {
      saved = await platform.readFile(path);
    } catch (error, stack) {
      logFailure('Reading canvas failed; keeping file untouched', error, stack);
      return CanvasOpenResult.unreadable;
    }
    if (saved == null) return CanvasOpenResult.notFound;
    return _openDocument(saved, path: path);
  }

  Future<CanvasOpenResult> _openDocument(
    Uint8List bytes, {
    required String path,
    CanvasHandle? handle,
  }) async {
    try {
      final id = await core.openDocument(bytes: bytes);
      _handle = handle;
      _path = path;
      _pendingCreatePath = null;
      _createParentDirectory = false;
      _canvasId = id;
      _autosave = Autosave(this, onFailure: onSaveFailure);
      return CanvasOpenResult.opened;
    } catch (error, stack) {
      logFailure('Parsing canvas failed; keeping file untouched', error, stack);
      return CanvasOpenResult.unreadable;
    }
  }

  Future<void> createAt(String path, {bool createParentDirectory = false, core.NewCanvasConfig? config}) async {
    await flush();
    _requireSaved();
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final id = LocalStore.newCanvasId();
    _handle = null;
    _path = path;
    _pendingCreatePath = path;
    _createParentDirectory = createParentDirectory;
    _canvasId = id;
    _autosave = Autosave(
      this,
      supported: platform.isLinuxCanvasFileSupported || _path != null,
      onFailure: onSaveFailure,
    );
    if (config != null) core.newConfiguredCanvas(config: config);
  }

  static Future<PreviewOut> preview(List<int> bytes, {required int maxPoints}) =>
      core.previewStrokes(bytes: bytes, maxPoints: maxPoints);

  static Future<core.FileClass> inspect(Uint8List bytes) => core.inspectCanvasBytes(bytes: bytes);

  Future<void> flush() => _autosave?.flush() ?? Future.value();

  Future<core.RenameFileOut> rename(String newFileName) async {
    if (!platform.isLinuxCanvasFileSupported) {
      return const core.RenameFileOut(status: core.RenameStatus.unsupported);
    }
    await flush();
    if (hasUnsavedChanges) {
      return const core.RenameFileOut(
        status: core.RenameStatus.failed,
        message: 'pending save failed',
      );
    }
    if (_handle == null && _pendingCreatePath != null) {
      try {
        await save();
      } catch (error) {
        return core.RenameFileOut(status: core.RenameStatus.failed, message: error.toString());
      }
    }
    final handle = _handle;
    if (handle == null) {
      return const core.RenameFileOut(
        status: core.RenameStatus.failed,
        message: 'no open canvas handle',
      );
    }
    final out = await core.canvasFileRename(handle: handle, newName: newFileName);
    if (out.status == core.RenameStatus.ok && out.handle != null) {
      _handle = out.handle;
      _path = out.handle!.path;
    }
    return out;
  }

  Future<void> saveCopy() async {
    if (!hasUnsavedChanges || _lastOutcome == core.SaveStatus.saved) return;
    _copyRequested = true;
    await flush();
  }

  Future<core.SaveFileOut> _createCopy(Uint8List id) async {
    final base = p.withoutExtension(_path!);
    final bytes = await core.saveDocument(canvasId: id);
    for (var number = 1; ; number++) {
      final suffix = number == 1 ? '' : ' $number';
      final result = await core.canvasFileCreate(
        path: '$base (copy)$suffix.cnvl',
        bytes: bytes,
        journalDir: _journalDirectory!,
      );
      if (result.status == core.CreateStatus.exists) continue;
      if (result.status != core.CreateStatus.ok) {
        throw CanvasSaveException(core.SaveStatus.failed, result.message);
      }
      return core.SaveFileOut(status: core.SaveStatus.saved, handle: result.handle);
    }
  }

  @override
  Future<void> save() async {
    final copying = _copyRequested;
    final id = copying ? LocalStore.newCanvasId() : (_canvasId ??= LocalStore.newCanvasId());
    final saved = copying ? await _createCopy(id) : await _write(id);
    if (saved.status != core.SaveStatus.saved) {
      _recordFailure(saved.status, saved.message);
    }
    if (platform.isLinuxCanvasFileSupported) {
      _handle = saved.handle!;
      _path = saved.handle!.path;
    }
    _canvasId = id;
    _copyRequested = false;
    _pendingCreatePath = null;
    _createParentDirectory = false;
    _lastOutcome = saved.status;
    if (copying) onCopied?.call();
    onSaveOutcome?.call(saved.status);
  }

  Future<core.SaveFileOut> _write(Uint8List id) async {
    final core.SaveTarget target;
    if (!platform.isLinuxCanvasFileSupported) {
      final path = _path;
      if (path == null) {
        throw UnsupportedError('local canvas files are not supported on this platform');
      }
      target = core.pathTarget(path: path);
    } else {
      final journalDir = _journalDirectory;
      if (journalDir == null) {
        _recordFailure(core.SaveStatus.failed, 'missing journal directory');
      }
      final handle = _handle;
      if (handle != null) {
        target = core.saveTarget(handle: handle, journalDir: journalDir);
      } else {
        final path = _pendingCreatePath;
        if (path == null) {
          _recordFailure(core.SaveStatus.failed, 'no target path');
        }
        if (_createParentDirectory) {
          await platform.ensureParentDirectory(path);
        }
        target = core.createTarget(path: path, journalDir: journalDir);
      }
    }

    return core.saveCanvas(target: target, canvasId: id);
  }

  Never _recordFailure(core.SaveStatus status, String? message) {
    _lastOutcome = status;
    onSaveOutcome?.call(status);
    throw CanvasSaveException(status, message);
  }
}
