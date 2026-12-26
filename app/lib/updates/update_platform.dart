import 'dart:io';

import 'package:flutter/services.dart';

import '../canvas/adapters/failure_log.dart';
import 'install_kind.dart';

const androidUpdates = MethodChannel('canvelis/updates');

Uri releaseNotes(String version) => Uri.https(
  'github.com',
  '/Soliman-Elhassanein/canvelis/releases/tag/v$version',
);

Future<bool> openUpdateTarget(String target, {bool runInstaller = false}) async {
  try {
    if (Platform.isIOS) return await androidUpdates.invokeMethod<bool>('openUrl', target) ?? false;
    if (Platform.isAndroid) {
      await androidUpdates.invokeMethod<void>('openUrl', target);
      return true;
    }
    if (runInstaller) {
      await Process.start(target, [], mode: ProcessStartMode.detached);
      return true;
    }
    if (Platform.isWindows) {
      await Process.start('explorer.exe', [target]);
      return true;
    }
    final command = Platform.isMacOS ? 'open' : 'xdg-open';
    return (await Process.run(command, [target])).exitCode == 0;
  } on PlatformException {
    return false;
  } on ProcessException {
    return false;
  }
}

Future<bool> openDownloadedUpdate(InstallKind kind, String path) async {
  if (kind == InstallKind.androidGithub) {
    try {
      if (await androidUpdates.invokeMethod<bool>('canInstall') != true) {
        await androidUpdates.invokeMethod<void>('openInstallSettings');
        return false;
      }
      await androidUpdates.invokeMethod<void>('installApk', path);
      return true;
    } on PlatformException catch (error, stack) {
      logFailure('Opening a downloaded update failed', error, stack);
      return false;
    }
  }
  final opened = await switch (kind) {
    InstallKind.windowsMachine => openUpdateTarget(path, runInstaller: true),
    InstallKind.windowsPortable || InstallKind.linuxReadOnly =>
      openUpdateTarget(File(path).parent.path),
    _ => openUpdateTarget(path),
  };
  if (!opened) logFailure('Opening a downloaded update failed', kind);
  return opened;
}
