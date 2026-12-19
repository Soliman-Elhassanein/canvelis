import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../canvas/adapters/local_store_web.dart' if (dart.library.io) '../canvas/adapters/local_store_io.dart' as platform;
import 'install_kind.dart';
import 'update_installer.dart';
import 'update_platform.dart';
import 'update_service.dart';
import 'update_source.dart' as source;
import 'update_state.dart';

/// The app's one entry point to updates: start-up checks, the daily check, install on close.
class AppUpdates {
  AppUpdates(this.service, this.installer, {this.androidInstaller});

  InstallKind get kind => service.kind;
  final String? androidInstaller;
  final UpdateService service;
  final UpdateInstaller installer;

  /// The "Install updates automatically" setting; off means check and ask first.
  bool autoUpdate = true;
  Timer? _firstCheck;
  Timer? _hourly;

  ValueListenable<UpdateStatus> get status => service.status;
  UpdateStateStore get stateStore => service.stateStore;

  /// Call first in `main()`. Returns null when this build has nowhere to keep update state, and
  /// `exitNow` when an update or a rollback just took over and this process must end.
  static Future<(AppUpdates?, StartAction)> start() async {
    final androidPaths = Platform.isAndroid
        ? await androidUpdates.invokeMapMethod<String, String>('directories')
        : null;
    final androidInstaller = Platform.isAndroid
        ? await androidUpdates.invokeMethod<String>('installSource')
        : null;
    final data = androidPaths?['data'] ?? platform.dataDirectory();
    if (data == null) return (null, StartAction.carryOn);
    final paths = InstallPaths.current();
    final kind = detectInstallKind(InstallFacts(
      os: Platform.operatingSystem,
      executablePath: paths.executable,
      isDevelopmentBuild: source.isDevelopmentBuild,
      appImagePath: paths.appImage,
      androidInstaller: androidInstaller,
      localAppData: Platform.environment['LOCALAPPDATA'],
      canWrite: _canWrite,
    ));
    final store = UpdateStateStore('$data/updates');
    final installer = UpdateInstaller(kind: kind, stateStore: store, paths: paths);
    final action = await installer.onStart();
    final home = Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    final downloads = switch (kind) {
      InstallKind.androidGithub => '${androidPaths!['cache']}/updates',
      InstallKind.linuxAppImage => File(paths.appImage!).parent.path,
      InstallKind.linuxDeb || InstallKind.linuxReadOnly ||
      InstallKind.windowsMachine || InstallKind.windowsPortable when home != null =>
        '$home/Downloads/Canvelis',
      _ => store.folder,
    };
    final service = UpdateService(kind: kind, stateStore: store, downloadFolder: downloads);
    return (AppUpdates(service, installer, androidInstaller: androidInstaller), action);
  }

  static bool _canWrite(String folder) {
    try {
      final probe = File('$folder/.canvelis-write-test-$pid');
      probe.writeAsStringSync('');
      probe.deleteSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// The first Desk or canvas frame: the running version works, and automatic checks may begin.
  void onFirstFrame() {
    installer.markHealthy();
    if (kind == InstallKind.development || kind == InstallKind.store) return;
    _firstCheck ??= Timer(const Duration(seconds: 10), _autoCheck);
    _hourly ??= Timer.periodic(const Duration(hours: 1), (_) => _autoCheck());
  }

  Future<void> _autoCheck() async {
    if (!service.autoCheckDue()) return;
    final result = await service.check();
    if (autoUpdate && service.shouldInstallAutomatically(result)) await service.download();
  }

  /// The user is closing the app: a ready update installs now.
  Future<void> onExit() async {
    _firstCheck?.cancel();
    _hourly?.cancel();
    await installer.onCleanExit();
  }

  Future<void> checkManually() async {
    final result = await service.check(manual: true);
    if (autoUpdate && service.shouldInstallAutomatically(result)) {
      await service.download();
    }
  }

  Future<bool> installAvailable() async {
    if (kind == InstallKind.store) {
      final url = androidInstaller == 'com.huawei.appmarket'
          ? 'appmarket://details?id=com.canvelis.canvelis'
          : 'market://details?id=com.canvelis.canvelis';
      return openUpdateTarget(url);
    }
    final result = await service.download();
    if (result is! UpdateReady || kind.selfUpdating) return true;
    return openDownloadedUpdate(kind, result.path);
  }

  String? takeUpdatedVersion() {
    final state = stateStore.loadSync();
    if (state.justUpdatedTo == null) return null;
    stateStore.saveSync(state.copyWith(clearJustUpdatedTo: true));
    return state.justUpdatedTo;
  }

  bool takeAvailabilityNotice(UpdateAvailable available) {
    if (autoUpdate || !kind.selfUpdating || available.skippedAfterFailure) return false;
    final state = stateStore.loadSync();
    if (state.noticeShownFor == available.version) return false;
    stateStore.saveSync(state.copyWith(noticeShownFor: available.version));
    return true;
  }
}
