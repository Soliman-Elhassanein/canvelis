import 'dart:developer' as developer;
import 'dart:typed_data';

import 'local_store.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'src/rust/api.dart' as core;
import 'src/rust/canvas_file.dart';

enum CanvasOpenResult { opened, notFound, unreadable }

class CanvasSaveException implements Exception {
  const CanvasSaveException(this.status, [this.message]);

  final core.SaveStatus status;
  final String? message;

  @override
  String toString() =>
      message == null ? 'CanvasSaveException(${status.name})' : 'CanvasSaveException(${status.name}: $message)';
}

/// Manages one open canvas at a time, routing Linux saves through `canvas_file`
/// so moved, replaced, modified, or read-only files fail closed without clobbering.
class CanvasSession {
  CanvasSession({String? journalDirectory, this.onSaveOutcome, this.onSaveFailure})
    : _journalDirectory = journalDirectory ?? _defaultJournalDirectory();

  final String? _journalDirectory;
  final void Function(core.SaveStatus status)? onSaveOutcome;
  final void Function(Object error)? onSaveFailure;

  Autosave? _autosave;
  CanvasHandle? _handle;
  String? _path;
  String? _pendingCreatePath;
  bool _createParentDirectory = false;
  Uint8List? _canvasId;
  core.SaveStatus? _lastOutcome;

  Autosave? get autosave => _autosave;
  CanvasHandle? get handle => _handle;
  String? get path => _path;
  Uint8List? get canvasId => _canvasId;
  core.SaveStatus? get lastOutcome => _lastOutcome;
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
        developer.log('Reading canvas failed; keeping file untouched', error: opened.message);
        return CanvasOpenResult.unreadable;
      case core.OpenStatus.ok:
        break;
    }
    try {
      final id = await core.openDocument(bytes: opened.bytes);
      _handle = opened.handle;
      _path = opened.handle!.path;
      _pendingCreatePath = null;
      _createParentDirectory = false;
      _canvasId = id;
      _autosave = Autosave.custom(
        writer: _writeCurrent,
        canvasId: id,
        onFailure: onSaveFailure,
      );
      return CanvasOpenResult.opened;
    } catch (error, stack) {
      developer.log('Parsing canvas failed; keeping file untouched', error: error, stackTrace: stack);
      return CanvasOpenResult.unreadable;
    }
  }

  Future<CanvasOpenResult> _openFallback(String path) async {
    final Uint8List? saved;
    try {
      saved = await platform.readFile(path);
    } catch (error, stack) {
      developer.log('Reading canvas failed; keeping file untouched', error: error, stackTrace: stack);
      return CanvasOpenResult.unreadable;
    }
    if (saved == null) return CanvasOpenResult.notFound;
    try {
      final id = await core.openDocument(bytes: saved);
      _handle = null;
      _path = path;
      _pendingCreatePath = null;
      _createParentDirectory = false;
      _canvasId = id;
      _autosave = Autosave.custom(
        writer: _writeCurrent,
        canvasId: id,
        onFailure: onSaveFailure,
      );
      return CanvasOpenResult.opened;
    } catch (error, stack) {
      developer.log('Parsing canvas failed; keeping file untouched', error: error, stackTrace: stack);
      return CanvasOpenResult.unreadable;
    }
  }

  Future<void> createAt(String path, {bool createParentDirectory = false}) async {
    await flush();
    _requireSaved();
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final id = LocalStore.newCanvasId();
    _handle = null;
    _path = path;
    _pendingCreatePath = path;
    _createParentDirectory = createParentDirectory;
    _canvasId = id;
    _autosave = Autosave.custom(
      writer: _writeCurrent,
      supported: platform.isLinuxCanvasFileSupported || _path != null,
      canvasId: id,
      onFailure: onSaveFailure,
    );
  }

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
        await _writeCurrent(_canvasId ??= LocalStore.newCanvasId());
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

  Future<void> _writeCurrent(Uint8List id) async {
    final bytes = await core.saveDocument(canvasId: id);
    if (!platform.isLinuxCanvasFileSupported) {
      final target = _path;
      if (target == null) {
        throw UnsupportedError('local canvas files are not supported on this platform');
      }
      await platform.writeFile(target, bytes);
      _lastOutcome = core.SaveStatus.saved;
      onSaveOutcome?.call(core.SaveStatus.saved);
      return;
    }

    final journalDir = _journalDirectory;
    if (journalDir == null) {
      _recordFailure(core.SaveStatus.failed, 'missing journal directory');
    }

    final handle = _handle;
    if (handle == null) {
      final createPath = _pendingCreatePath;
      if (createPath == null) {
        _recordFailure(core.SaveStatus.failed, 'no target path');
      }
      if (_createParentDirectory) {
        await platform.ensureParentDirectory(createPath);
      }
      final created = await core.canvasFileCreate(
        path: createPath,
        bytes: bytes,
        journalDir: journalDir,
      );
      switch (created.status) {
        case core.CreateStatus.ok:
          _handle = created.handle!;
          _path = created.handle!.path;
          _pendingCreatePath = null;
          _createParentDirectory = false;
          _lastOutcome = core.SaveStatus.saved;
          onSaveOutcome?.call(core.SaveStatus.saved);
          return;
        case core.CreateStatus.exists:
          _recordFailure(core.SaveStatus.replaced, created.message);
        case core.CreateStatus.unsupported:
          _recordFailure(core.SaveStatus.unsupported, created.message);
        case core.CreateStatus.failed:
          _recordFailure(core.SaveStatus.failed, created.message);
      }
    }

    final saved = await core.canvasFileSave(
      handle: handle,
      bytes: bytes,
      journalDir: journalDir,
    );
    if (saved.status == core.SaveStatus.saved) {
      _handle = saved.handle!;
      _path = saved.handle!.path;
      _lastOutcome = core.SaveStatus.saved;
      onSaveOutcome?.call(core.SaveStatus.saved);
      return;
    }
    _recordFailure(saved.status, saved.message);
  }

  Never _recordFailure(core.SaveStatus status, String? message) {
    _lastOutcome = status;
    onSaveOutcome?.call(status);
    throw CanvasSaveException(status, message);
  }
}
