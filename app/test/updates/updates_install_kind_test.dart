import 'package:canvelis/updates/install_kind.dart';
import 'package:canvelis/updates/release_list.dart';
import 'package:flutter_test/flutter_test.dart';

InstallKind _kind(
  String os,
  String exe, {
  bool dev = false,
  String? appImage,
  String? localAppData,
  String? installer,
  Set<String> writable = const {},
}) =>
    detectInstallKind(InstallFacts(
      os: os,
      executablePath: exe,
      isDevelopmentBuild: dev,
      appImagePath: appImage,
      localAppData: localAppData,
      androidInstaller: installer,
      canWrite: writable.contains,
    ));

void main() {
  const local = r'C:\Users\mona\AppData\Local';

  test('a development build never updates, on any platform', () {
    for (final os in ['windows', 'linux', 'macos', 'android', 'ios']) {
      expect(_kind(os, '/x/canvelis', dev: true), InstallKind.development, reason: os);
    }
  });

  test('Windows: per-user installer, Program Files, or a portable folder', () {
    expect(_kind('windows', r'C:\Users\mona\AppData\Local\Programs\Canvelis\canvelis.exe', localAppData: local),
        InstallKind.windowsUser);
    expect(_kind('windows', r'c:\users\MONA\appdata\local\programs\canvelis\canvelis.exe', localAppData: local),
        InstallKind.windowsUser, reason: 'Windows paths ignore case');
    expect(_kind('windows', r'C:\Program Files\Canvelis\canvelis.exe', localAppData: local), InstallKind.windowsMachine);
    expect(_kind('windows', r'D:\Program Files (x86)\Canvelis\canvelis.exe', localAppData: local), InstallKind.windowsMachine);
    expect(_kind('windows', r'D:\Tools\canvelis\canvelis.exe', localAppData: local), InstallKind.windowsPortable);
    expect(_kind('windows', r'C:\Users\mona\AppData\Local\Programs\Other\canvelis.exe', localAppData: local),
        InstallKind.windowsPortable);
  });

  test('Linux: AppImage, .deb, a folder the user owns, or read-only', () {
    expect(_kind('linux', '/tmp/.mount_Canvel/canvelis', appImage: '/home/omar/Apps/Canvelis-x86_64.AppImage',
        writable: {'/home/omar/Apps'}), InstallKind.linuxAppImage);
    expect(_kind('linux', '/tmp/.mount_Canvel/canvelis', appImage: '/media/usb/Canvelis-x86_64.AppImage'),
        InstallKind.linuxReadOnly, reason: 'an AppImage it cannot replace gets the guided path');
    expect(_kind('linux', '/opt/canvelis/canvelis'), InstallKind.linuxDeb);
    expect(_kind('linux', '/home/omar/Apps/canvelis/canvelis', writable: {'/home/omar/Apps'}), InstallKind.linuxFolder);
    expect(_kind('linux', '/usr/local/canvelis/canvelis'), InstallKind.linuxReadOnly);
  });

  test('macOS: a bundle in a folder the user can write to, or read-only', () {
    expect(_kind('macos', '/Applications/Canvelis.app/Contents/MacOS/Canvelis', writable: {'/Applications'}),
        InstallKind.macosBundle);
    expect(_kind('macos', '/Volumes/Canvelis/Canvelis.app/Contents/MacOS/Canvelis'), InstallKind.macosReadOnly);
  });

  test('Android: store installs use the store; anything else came from GitHub', () {
    expect(_kind('android', '', installer: 'com.android.vending'), InstallKind.store);
    expect(_kind('android', '', installer: 'com.huawei.appmarket'), InstallKind.store);
    expect(_kind('android', '', installer: 'com.google.android.packageinstaller'), InstallKind.androidGithub);
    expect(_kind('android', ''), InstallKind.androidGithub);
  });

  test('iOS always uses the App Store', () => expect(_kind('ios', ''), InstallKind.store));

  test('each kind needs the right download, and only the right kinds update themselves', () {
    expect(InstallKind.windowsUser.package, PackageKey.windowsInstaller);
    expect(InstallKind.linuxAppImage.package, PackageKey.linuxAppImage);
    expect(InstallKind.linuxDeb.package, PackageKey.linuxDeb);
    expect(InstallKind.androidGithub.package, PackageKey.androidApk);
    expect(InstallKind.store.package, isNull);
    expect(InstallKind.values.where((k) => k.selfUpdating),
        [InstallKind.windowsUser, InstallKind.linuxAppImage, InstallKind.linuxFolder, InstallKind.macosBundle]);
  });
}
