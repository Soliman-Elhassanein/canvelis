import 'release_list.dart';

/// How this copy of Canvelis was installed, which decides how it updates.
enum InstallKind {
  windowsUser(PackageKey.windowsInstaller, selfUpdating: true),
  windowsMachine(PackageKey.windowsInstaller),
  windowsPortable(PackageKey.windowsZip),
  linuxAppImage(PackageKey.linuxAppImage, selfUpdating: true),
  linuxFolder(PackageKey.linuxTarball, selfUpdating: true),
  linuxDeb(PackageKey.linuxDeb),
  linuxReadOnly(PackageKey.linuxTarball),
  macosBundle(PackageKey.macosZip, selfUpdating: true),
  macosReadOnly(PackageKey.macosZip),
  androidGithub(PackageKey.androidApk),
  store(null),
  development(null);

  const InstallKind(this.package, {this.selfUpdating = false});

  /// The download this kind needs; null when updates come from a store or not at all.
  final PackageKey? package;

  /// Installs updates by itself when the app closes.
  final bool selfUpdating;
}

/// Store apps that install Canvelis; any other installer means the APK came from GitHub.
const storeInstallers = {'com.android.vending', 'com.huawei.appmarket'};

/// What the running app knows about itself, gathered by the caller so the rules stay testable.
class InstallFacts {
  const InstallFacts({
    required this.os,
    required this.executablePath,
    required this.isDevelopmentBuild,
    this.appImagePath,
    this.localAppData,
    this.androidInstaller,
    required this.canWrite,
  });

  /// `Platform.operatingSystem`: `windows`, `linux`, `macos`, `android` or `ios`.
  final String os;
  final String executablePath;
  final bool isDevelopmentBuild;

  /// The `APPIMAGE` environment variable, set by the AppImage runtime.
  final String? appImagePath;

  /// The `LOCALAPPDATA` environment variable on Windows.
  final String? localAppData;

  /// The Android installer package name, or null.
  final String? androidInstaller;

  /// Whether this user can create files in a folder.
  final bool Function(String folder) canWrite;
}

InstallKind detectInstallKind(InstallFacts facts) {
  if (facts.isDevelopmentBuild) return InstallKind.development;
  switch (facts.os) {
    case 'windows':
      final exe = facts.executablePath.toLowerCase().replaceAll('/', r'\');
      final local = facts.localAppData?.toLowerCase().replaceAll('/', r'\');
      if (local != null && local.isNotEmpty && exe.startsWith('$local\\programs\\canvelis\\')) {
        return InstallKind.windowsUser;
      }
      if (RegExp(r'^[a-z]:\\program files( \(x86\))?\\').hasMatch(exe)) return InstallKind.windowsMachine;
      return InstallKind.windowsPortable;
    case 'linux':
      final appImage = facts.appImagePath;
      if (appImage != null && appImage.isNotEmpty) {
        return facts.canWrite(_parentOf(appImage)) ? InstallKind.linuxAppImage : InstallKind.linuxReadOnly;
      }
      if (facts.executablePath.startsWith('/opt/canvelis/')) return InstallKind.linuxDeb;
      return facts.canWrite(_parentOf(_parentOf(facts.executablePath)))
          ? InstallKind.linuxFolder
          : InstallKind.linuxReadOnly;
    case 'macos':
      final bundle = RegExp(r'^(.*\.app)/').firstMatch(facts.executablePath)?.group(1);
      return bundle != null && facts.canWrite(_parentOf(bundle))
          ? InstallKind.macosBundle
          : InstallKind.macosReadOnly;
    case 'android':
      return storeInstallers.contains(facts.androidInstaller) ? InstallKind.store : InstallKind.androidGithub;
    default:
      return InstallKind.store;
  }
}

String _parentOf(String path) {
  final cut = path.lastIndexOf(RegExp(r'[/\\]'));
  return cut <= 0 ? '/' : path.substring(0, cut);
}
