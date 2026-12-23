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

  String get _installed => kind == InstallKind.linuxAppImage ? paths.appImage! : paths.appFolder;

  String? get _previousPath => switch (kind) {
        InstallKind.linuxAppImage || InstallKind.linuxFolder => '$_installed.prev',
        InstallKind.windowsUser => '${stateStore.folder}/previous',
        _ => null,
      };

  Future<StartAction> onStart() async {
    if (!kind.selfUpdating) return StartAction.carryOn;
    var state = stateStore.loadSync();
    final pending = state.pending;
    if (pending != null && pending.version == runningVersion) {
      if (state.launchAttempts >= failedStartsBeforeRollback) {
        final rolledBack = await _attempt('Bringing back the version before an update failed', () => _rollBack(pending));
        return rolledBack ? StartAction.exitNow : StartAction.carryOn;
      }
      stateStore.saveSync(state.copyWith(launchAttempts: state.launchAttempts + 1));
      return StartAction.carryOn;
    }
    if (pending != null && pending.previousVersion == runningVersion) {
      _skip(pending.version);
    } else if (pending != null) {
      stateStore.saveSync(state.copyWith(clearPending: true, launchAttempts: 0));
    }
    return await _installReady(relaunch: true) ? StartAction.exitNow : StartAction.carryOn;
  }

  void markHealthy() {
    final state = stateStore.loadSync();
    final pending = state.pending;
    if (pending == null || pending.version != runningVersion) return;
    final saved = stateStore.saveSync(
        state.copyWith(clearPending: true, launchAttempts: 0, justUpdatedTo: pending.version));
    if (saved) _clearAway(pending.previousPath);
  }

  Future<void> onCleanExit() async {
    final state = stateStore.loadSync();
    if (state.launchAttempts != 0) stateStore.saveSync(state.copyWith(launchAttempts: 0));
    await _installReady(relaunch: false);
  }

  Future<bool> _installReady({required bool relaunch}) => _attempt('Installing an update failed', () async {
        final ready = stateStore.loadSync().ready;
        if (!kind.selfUpdating || ready == null || ready.version == runningVersion) return false;
        return !_otherCopiesRunning() && await _install(ready, relaunch: relaunch);
      });

  static Future<bool> _attempt(String failure, Future<bool> Function() step) async {
    try {
      return await step();
    } catch (error, stack) {
      logFailure(failure, error, stack);
      return false;
    }
  }

  void _skip(String version) {
    final state = stateStore.loadSync();
    stateStore.saveSync(state.copyWith(
      clearReady: state.ready?.version == version,
      clearPending: true,
      launchAttempts: 0,
      rolledBack: [...state.rolledBack, version],
      rolledBackFrom: version,
    ));
  }

  Future<bool> _install(ReadyUpdate ready, {required bool relaunch}) async {
    final previousPath = _previousPath;
    if (ready.package != kind.package?.wireName || previousPath == null) return false;
    if (!File(ready.path).existsSync() && !Directory(ready.path).existsSync()) {
      logFailure('Installing an update failed; the download is gone');
      stateStore.saveSync(stateStore.loadSync().copyWith(clearReady: true));
      return false;
    }
    final recorded = stateStore.saveSync(stateStore.loadSync().copyWith(
      clearReady: true,
      pending: PendingUpdate(version: ready.version, previousVersion: runningVersion, previousPath: previousPath),
      launchAttempts: 0,
    ));
    if (!recorded) return false;
    final installed = await _attempt('Installing an update failed',
        () => _putInPlace(ready.path, previousPath, relaunch: relaunch));
    if (!installed) _skip(ready.version);
    if (!installed || kind != InstallKind.windowsUser) _clearAway(ready.path);
    return installed;
  }

  Future<bool> _putInPlace(String download, String previousPath, {required bool relaunch}) async {
    if (kind == InstallKind.windowsUser) {
      _delete(previousPath);
      _copyFolder(paths.appFolder, previousPath);
      await _startDetached(download, [
        '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER',
        if (relaunch) '/RELAUNCH',
      ]);
      return true;
    }
    if (kind == InstallKind.linuxAppImage) {
      Process.runSync('chmod', ['755', download]);
      if (FileStat.statSync(download).mode & 64 == 0) throw FileSystemException('Not runnable', download);
      _replace(_installed, download, previousPath);
    } else {
      final staged = '$_installed.new';
      try {
        _delete(staged);
        Directory(staged).createSync();
        final tar = Process.runSync('tar', ['-xzf', download, '-C', staged]);
        if (tar.exitCode != 0) {
          logFailure('Unpacking an update failed', tar.exitCode);
          return false;
        }
        _replace(_installed, staged, previousPath);
      } finally {
        _clearAway(staged);
      }
    }
    if (!relaunch) return true;
    try {
      await _relaunch();
    } catch (_) {
      _replace(_installed, previousPath, '$_installed.failed');
      _clearAway('$_installed.failed');
      rethrow;
    }
    return true;
  }

  Future<bool> _rollBack(PendingUpdate pending) async {
    final previousPath = pending.previousPath;
    if (FileSystemEntity.typeSync(previousPath) == FileSystemEntityType.notFound) {
      logFailure('Bringing back the version before an update failed; it is gone');
      _skip(pending.version);
      return false;
    }
    if (kind == InstallKind.windowsUser) {
      final script = 'Start-Sleep -Seconds 2; '
          "robocopy '$previousPath' '${paths.appFolder}' /MIR /NFL /NDL /NJH /NJS; "
          "Start-Process '${paths.executable}'";
      await _startDetached('powershell', ['-NoProfile', '-WindowStyle', 'Hidden', '-Command', script]);
      _skip(pending.version);
      return true;
    }
    final before = stateStore.loadSync();
    final failed = '$_installed.failed';
    _replace(_installed, previousPath, failed);
    _skip(pending.version);
    try {
      await _relaunch();
    } catch (_) {
      _replace(_installed, failed, previousPath);
      stateStore.saveSync(before);
      rethrow;
    }
    _clearAway(failed);
    return true;
  }

  Future<void> _relaunch() => _startDetached(paths.appImage ?? paths.executable, const []);

  static void _replace(String installed, String next, String aside) {
    _delete(aside);
    _move(installed, aside);
    try {
      _move(next, installed);
    } catch (_) {
      _move(aside, installed);
      rethrow;
    }
  }

  static void _move(String from, String to) {
    FileSystemEntity.isDirectorySync(from) ? Directory(from).renameSync(to) : File(from).renameSync(to);
  }

  static void _clearAway(String path) {
    try {
      _delete(path);
    } on FileSystemException catch (error, stack) {
      logFailure('Deleting old update files failed', error, stack);
    }
  }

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
