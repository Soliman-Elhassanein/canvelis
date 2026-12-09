import 'dart:io';

import 'package:canvelis/updates/install_kind.dart';
import 'package:canvelis/updates/update_installer.dart';
import 'package:canvelis/updates/update_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late UpdateStateStore store;
  late List<(String, List<String>)> launched;
  var othersRunning = false;

  setUp(() {
    root = Directory.systemTemp.createTempSync('canvelis-installer-');
    store = UpdateStateStore('${root.path}/data/updates');
    launched = [];
    othersRunning = false;
  });
  tearDown(() => root.deleteSync(recursive: true));

  UpdateInstaller installer(InstallKind kind, InstallPaths paths, String running) => UpdateInstaller(
        kind: kind,
        stateStore: store,
        paths: paths,
        runningVersion: running,
        startDetached: (exe, args) async => launched.add((exe, args)),
        otherCopiesRunning: () => othersRunning,
      );

  group('AppImage', () {
    late String appImage;
    late InstallPaths paths;

    setUp(() {
      Directory('${root.path}/Apps').createSync();
      appImage = '${root.path}/Apps/Canvelis-x86_64.AppImage';
      File(appImage).writeAsStringSync('version A');
      File('$appImage.download').writeAsStringSync('version B');
      paths = InstallPaths(executable: '/tmp/.mount_x/canvelis', appImage: appImage);
      store.saveSync(UpdateState(
        ready: ReadyUpdate(version: '0.3.0', package: 'linux-appimage', path: '$appImage.download', sha256: 'x'),
      ));
    });

    test('closing swaps in the new file, keeps the old one and marks it unproven', () async {
      await installer(InstallKind.linuxAppImage, paths, '0.2.0').onCleanExit();
      expect(File(appImage).readAsStringSync(), 'version B');
      expect(File('$appImage.prev').readAsStringSync(), 'version A');
      expect(Process.runSync('test', ['-x', appImage]).exitCode, 0, reason: 'the new AppImage can run');
      final state = store.loadSync();
      expect(state.ready, isNull);
      expect(state.pending?.version, '0.3.0');
      expect(state.pending?.previousVersion, '0.2.0');
      expect(launched, isEmpty, reason: 'the user closed the app on purpose; it does not reopen itself');
    });

    test('an update downloaded by another install type cannot replace the AppImage', () async {
      const version = '0.3.0';
      store.saveSync(UpdateState(
        ready: ReadyUpdate(version: version, package: 'linux-deb', path: '$appImage.download', sha256: 'x'),
      ));
      final current = installer(InstallKind.linuxAppImage, paths, '0.2.0');
      expect(await current.onStart(), StartAction.carryOn);
      await current.onCleanExit();
      expect(File(appImage).readAsStringSync(), 'version A');
      expect(File('$appImage.prev').existsSync(), isFalse);
      expect(store.loadSync().pending, isNull);
      expect(launched, isEmpty);
    });

    test('the first frame proves the update: the old copy goes and the note is set', () async {
      await installer(InstallKind.linuxAppImage, paths, '0.2.0').onCleanExit();
      final next = installer(InstallKind.linuxAppImage, paths, '0.3.0');
      expect(await next.onStart(), StartAction.carryOn);
      next.markHealthy();
      expect(File('$appImage.prev').existsSync(), isFalse);
      final state = store.loadSync();
      expect(state.pending, isNull);
      expect(state.launchAttempts, 0);
      expect(state.justUpdatedTo, '0.3.0');
    });

    test('two starts without a first frame bring the old version back', () async {
      await installer(InstallKind.linuxAppImage, paths, '0.2.0').onCleanExit();
      final broken = installer(InstallKind.linuxAppImage, paths, '0.3.0');
      expect(await broken.onStart(), StartAction.carryOn, reason: 'first failed start');
      expect(await broken.onStart(), StartAction.carryOn, reason: 'second failed start');
      expect(launched, isEmpty);
      expect(await broken.onStart(), StartAction.exitNow);
      expect(File(appImage).readAsStringSync(), 'version A');
      expect(File('$appImage.prev').existsSync(), isFalse);
      final state = store.loadSync();
      expect(state.rolledBack, ['0.3.0']);
      expect(state.rolledBackFrom, '0.3.0');
      expect(state.pending, isNull);
      expect(launched.single.$1, appImage, reason: 'the old version reopens');
    });

    test('quitting on purpose during start-up never counts as a failed start', () async {
      await installer(InstallKind.linuxAppImage, paths, '0.2.0').onCleanExit();
      final next = installer(InstallKind.linuxAppImage, paths, '0.3.0');
      for (var i = 0; i < 4; i++) {
        expect(await next.onStart(), StartAction.carryOn);
        await next.onCleanExit();
      }
      expect(File(appImage).readAsStringSync(), 'version B');
      expect(store.loadSync().rolledBack, isEmpty);
    });

    test('an update ready when the app stopped without closing installs at the next start', () async {
      expect(await installer(InstallKind.linuxAppImage, paths, '0.2.0').onStart(), StartAction.exitNow);
      expect(File(appImage).readAsStringSync(), 'version B');
      expect(launched.single.$1, appImage, reason: 'reopens as the new version');
      expect(store.loadSync().pending?.version, '0.3.0');
    });

    test('nothing installs while another copy is open', () async {
      othersRunning = true;
      await installer(InstallKind.linuxAppImage, paths, '0.2.0').onCleanExit();
      expect(File(appImage).readAsStringSync(), 'version A');
      expect(store.loadSync().ready, isNotNull);
    });

    test('a ready file that has gone is forgotten, not installed', () async {
      File('$appImage.download').deleteSync();
      await installer(InstallKind.linuxAppImage, paths, '0.2.0').onCleanExit();
      expect(File(appImage).readAsStringSync(), 'version A');
      expect(store.loadSync().ready, isNull);
    });
  });

  test('a tarball folder is replaced as a whole, and canvases elsewhere are untouched', () async {
    final folder = Directory('${root.path}/Apps/canvelis')..createSync(recursive: true);
    File('${folder.path}/canvelis').writeAsStringSync('A');
    File('${folder.path}/old-only.txt').writeAsStringSync('gone after the update');
    final canvas = File('${root.path}/Canvases/Notes.cnvl')..createSync(recursive: true);
    canvas.writeAsStringSync('my ink');
    final build = Directory('${root.path}/build')..createSync();
    File('${build.path}/canvelis').writeAsStringSync('B');
    Directory('${build.path}/lib').createSync();
    File('${build.path}/lib/core.so').writeAsStringSync('core B');
    final tarball = '${root.path}/Apps/canvelis-0.3.0-linux-x64.tar.gz.download';
    expect(Process.runSync('tar', ['-czf', tarball, '-C', build.path, '.']).exitCode, 0);
    store.saveSync(UpdateState(
      ready: ReadyUpdate(version: '0.3.0', package: 'linux-tarball', path: tarball, sha256: 'x'),
    ));

    await installer(InstallKind.linuxFolder, InstallPaths(executable: '${folder.path}/canvelis'), '0.2.0')
        .onCleanExit();

    expect(File('${folder.path}/canvelis').readAsStringSync(), 'B');
    expect(File('${folder.path}/lib/core.so').readAsStringSync(), 'core B');
    expect(File('${folder.path}/old-only.txt').existsSync(), isFalse);
    expect(File('${folder.path}.prev/canvelis').readAsStringSync(), 'A');
    expect(File(tarball).existsSync(), isFalse);
    expect(canvas.readAsStringSync(), 'my ink');
  });

  test('Windows: backs up the install folder, then runs the installer silently', () async {
    final folder = Directory('${root.path}/Local/Programs/Canvelis')..createSync(recursive: true);
    File('${folder.path}/canvelis.exe').writeAsStringSync('A');
    File('${folder.path}/data/app.so').createSync(recursive: true);
    final setup = File('${root.path}/data/updates/canvelis-0.3.0-windows-x64-setup.exe.download')
      ..createSync(recursive: true);
    store.saveSync(UpdateState(
      ready: ReadyUpdate(version: '0.3.0', package: 'windows-installer', path: setup.path, sha256: 'x'),
    ));
    await installer(InstallKind.windowsUser, InstallPaths(executable: '${folder.path}/canvelis.exe'), '0.2.0')
        .onCleanExit();
    expect(launched.single.$1, setup.path);
    expect(launched.single.$2, containsAll(['/VERYSILENT', '/SUPPRESSMSGBOXES', '/CURRENTUSER']));
    expect(launched.single.$2, isNot(contains('/RELAUNCH')));
    expect(File('${store.folder}/previous/canvelis.exe').readAsStringSync(), 'A');
    expect(File('${store.folder}/previous/data/app.so').existsSync(), isTrue);
    expect(store.loadSync().pending?.previousPath, '${store.folder}/previous');
  });

  test('copies that cannot update themselves never install or roll back', () async {
    store.saveSync(const UpdateState(
      ready: ReadyUpdate(version: '0.3.0', package: 'linux-deb', path: '/nowhere', sha256: 'x'),
    ));
    final deb = installer(InstallKind.linuxDeb, const InstallPaths(executable: '/opt/canvelis/canvelis'), '0.2.0');
    expect(await deb.onStart(), StartAction.carryOn);
    await deb.onCleanExit();
    expect(launched, isEmpty);
    expect(store.loadSync().ready, isNotNull);
  });
}
