import 'dart:io';

import '../canvas/adapters/failure_log.dart';
import 'install_kind.dart';
import 'update_source.dart' as source;
import 'update_state.dart';

class InstallPaths {
  const InstallPaths({required this.executable, this.appImage});

  final String executable;

  final String? appImage;

  String get appFolder => File(executable).parent.path;

  static InstallPaths current() =>
      InstallPaths(executable: Platform.resolvedExecutable, appImage: Platform.environment['APPIMAGE']);
}

enum StartAction { carryOn, exitNow }

typedef StartDetached = Future<void> Function(String executable, List<String> arguments);

Future<void> _spawnDetached(String executable, List<String> arguments) =>
    Process.start(executable, arguments, mode: ProcessStartMode.detached);

class UpdateInstaller {
  UpdateInstaller({
    required this.kind,
    required this.stateStore,
    required this.paths,
    this.runningVersion = source.appVersion,
    StartDetached? startDetached,
    bool Function()? otherCopiesRunning,
  })  : _startDetached = startDetached ?? _spawnDetached,
        _otherCopiesRunning = otherCopiesRunning ?? (() => _linuxOtherCopiesRunning(paths));

  final InstallKind kind;
  final UpdateStateStore stateStore;
  final InstallPaths paths;
  final String runningVersion;
  final StartDetached _startDetached;
  final bool Function() _otherCopiesRunning;

  static const failedStartsBeforeRollback = 2;

  String get _previousFolder => '${stateStore.folder}/previous';

  Future<StartAction> onStart() async {
    if (!kind.selfUpdating) return StartAction.carryOn;
    var state = stateStore.loadSync();
    final pending = state.pending;
    if (pending != null && pending.version == runningVersion) {
      if (state.launchAttempts >= failedStartsBeforeRollback) {
        await _rollBack(pending);
        return StartAction.exitNow;
      }
      stateStore.saveSync(state.copyWith(launchAttempts: state.launchAttempts + 1));
      return StartAction.carryOn;
    }
    if (pending != null) {
      state = state.copyWith(clearPending: true, launchAttempts: 0);
      stateStore.saveSync(state);
    }
    final ready = state.ready;
    if (ready != null && ready.version != runningVersion && !_otherCopiesRunning()) {
      if (await _apply(ready, relaunch: true)) return StartAction.exitNow;
    }
    return StartAction.carryOn;
  }

  void markHealthy() {
    final state = stateStore.loadSync();
    final pending = state.pending;
    if (pending == null || pending.version != runningVersion) return;
    _delete(pending.previousPath);
    stateStore.saveSync(state.copyWith(clearPending: true, launchAttempts: 0, justUpdatedTo: pending.version));
  }

  Future<void> onCleanExit() async {
    var state = stateStore.loadSync();
    if (state.launchAttempts != 0) {
      state = state.copyWith(launchAttempts: 0);
      stateStore.saveSync(state);
    }
    final ready = state.ready;
    if (!kind.selfUpdating || ready == null || ready.version == runningVersion) return;
    if (_otherCopiesRunning()) return;
    await _apply(ready, relaunch: false);
  }

  Future<bool> _apply(ReadyUpdate ready, {required bool relaunch}) async {
    try {
      return await _install(ready, relaunch: relaunch);
    } catch (error, stack) {
      logFailure('Installing an update failed', error, stack);
      rethrow;
    }
  }

  Future<bool> _install(ReadyUpdate ready, {required bool relaunch}) async {
    if (ready.package != kind.package?.wireName) return false;
    if (!File(ready.path).existsSync() && !Directory(ready.path).existsSync()) {
      logFailure('Installing an update failed; the download is gone');
      stateStore.saveSync(stateStore.loadSync().copyWith(clearReady: true));
      return false;
    }
    final String previousPath;
    switch (kind) {
      case InstallKind.linuxAppImage:
        final current = paths.appImage!;
        previousPath = '$current.prev';
        _delete(previousPath);
        Process.runSync('chmod', ['755', ready.path]);
        File(current).renameSync(previousPath);
        File(ready.path).renameSync(current);
      case InstallKind.linuxFolder:
        final folder = paths.appFolder;
        final staged = '$folder.new';
        previousPath = '$folder.prev';
        _delete(staged);
        Directory(staged).createSync();
        final tar = Process.runSync('tar', ['-xzf', ready.path, '-C', staged]);
        if (tar.exitCode != 0) {
          logFailure('Unpacking an update failed', tar.exitCode);
          _delete(staged);
          return false;
        }
        _delete(previousPath);
        Directory(folder).renameSync(previousPath);
        Directory(staged).renameSync(folder);
        _delete(ready.path);
      case InstallKind.windowsUser:
        previousPath = _previousFolder;
        _delete(previousPath);
        _copyFolder(paths.appFolder, previousPath);
        await _startDetached(ready.path, [
          '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER',
          if (relaunch) '/RELAUNCH',
        ]);
      default:
        return false;
    }
    stateStore.saveSync(stateStore.loadSync().copyWith(
      clearReady: true,
      pending: PendingUpdate(version: ready.version, previousVersion: runningVersion, previousPath: previousPath),
      launchAttempts: 0,
    ));
    if (relaunch && kind != InstallKind.windowsUser) await _relaunch();
    return true;
  }

  Future<void> _rollBack(PendingUpdate pending) async {
    switch (kind) {
      case InstallKind.linuxAppImage:
        final current = paths.appImage!;
        if (File(pending.previousPath).existsSync()) {
          File(current).deleteSync();
          File(pending.previousPath).renameSync(current);
        }
      case InstallKind.linuxFolder:
        final folder = paths.appFolder;
        if (Directory(pending.previousPath).existsSync()) {
          Directory(folder).renameSync('$folder.failed');
          Directory(pending.previousPath).renameSync(folder);
          _delete('$folder.failed');
        }
      case InstallKind.windowsUser:
        final script = 'Start-Sleep -Seconds 2; '
            "robocopy '${pending.previousPath}' '${paths.appFolder}' /MIR /NFL /NDL /NJH /NJS; "
            "Start-Process '${paths.executable}'";
        await _startDetached('powershell', ['-NoProfile', '-WindowStyle', 'Hidden', '-Command', script]);
      default:
        return;
    }
    final state = stateStore.loadSync();
    stateStore.saveSync(state.copyWith(
      clearPending: true,
      launchAttempts: 0,
      rolledBack: [...state.rolledBack, pending.version],
      rolledBackFrom: pending.version,
    ));
    if (kind != InstallKind.windowsUser) await _relaunch();
  }

  Future<void> _relaunch() => _startDetached(paths.appImage ?? paths.executable, const []);

  static void _delete(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      Directory(path).deleteSync(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      File(path).deleteSync();
    }
  }

  static void _copyFolder(String from, String to) {
    for (final entity in Directory(from).listSync(recursive: true, followLinks: false)) {
      final target = '$to${entity.path.substring(from.length)}';
      if (entity is Directory) {
        Directory(target).createSync(recursive: true);
      } else if (entity is File) {
        File(target).parent.createSync(recursive: true);
        entity.copySync(target);
      }
    }
  }

  static bool _linuxOtherCopiesRunning(InstallPaths paths) {
    if (!Platform.isLinux) return false;
    for (final entry in Directory('/proc').listSync(followLinks: false)) {
      final other = int.tryParse(entry.path.split('/').last);
      if (other == null || other == pid) continue;
      try {
        if (paths.appImage != null) {
          final environ = File('/proc/$other/environ').readAsStringSync();
          if (environ.split('\u0000').contains('APPIMAGE=${paths.appImage}')) return true;
        } else if (Link('/proc/$other/exe').targetSync() == paths.executable) {
          return true;
        }
      } on FileSystemException {
        continue;
      }
    }
    return false;
  }
}
