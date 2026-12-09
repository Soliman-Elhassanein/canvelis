import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../local_store_web.dart' if (dart.library.io) '../local_store_io.dart' as platform;
import 'install_kind.dart';
import 'update_installer.dart';
import 'update_service.dart';
import 'update_source.dart' as source;
import 'update_state.dart';

/// The app's one entry point to updates: start-up checks, the daily check, install on close.
class AppUpdates {
  AppUpdates._(this.kind, this.service, this.installer);

  final InstallKind kind;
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
    final data = platform.dataDirectory();
    if (data == null) return (null, StartAction.carryOn);
    final paths = InstallPaths.current();
    final kind = detectInstallKind(InstallFacts(
      os: Platform.operatingSystem,
      executablePath: paths.executable,
      isDevelopmentBuild: source.isDevelopmentBuild,
      appImagePath: paths.appImage,
      localAppData: Platform.environment['LOCALAPPDATA'],
      canWrite: _canWrite,
    ));
    final store = UpdateStateStore('$data/updates');
    final installer = UpdateInstaller(kind: kind, stateStore: store, paths: paths);
    final action = await installer.onStart();
    final downloads = kind == InstallKind.linuxAppImage ? File(paths.appImage!).parent.path : store.folder;
    final service = UpdateService(kind: kind, stateStore: store, downloadFolder: downloads);
    return (AppUpdates._(kind, service, installer), action);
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

  /// One-time notes for the Desk; each is cleared once read.
  ({String? updatedTo, String? rolledBackFrom}) takeNotes() {
    final state = stateStore.loadSync();
    if (state.justUpdatedTo == null && state.rolledBackFrom == null) return (updatedTo: null, rolledBackFrom: null);
    stateStore.saveSync(state.copyWith(clearJustUpdatedTo: true, clearRolledBackFrom: true));
    return (updatedTo: state.justUpdatedTo, rolledBackFrom: state.rolledBackFrom);
  }
}
