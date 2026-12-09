import 'dart:convert';

/// Which download a copy of Canvelis needs. The names are the keys in `latest.json`.
enum PackageKey {
  windowsInstaller('windows-installer'),
  windowsZip('windows-zip'),
  linuxAppImage('linux-appimage'),
  linuxTarball('linux-tarball'),
  linuxDeb('linux-deb'),
  androidApk('android-apk'),
  macosZip('macos-zip');

  const PackageKey(this.wireName);

  final String wireName;
}

class ReleaseDownload {
  const ReleaseDownload({required this.url, required this.size, required this.sha256});

  final Uri url;
  final int size;

  /// 64 lowercase hex digits.
  final String sha256;
}

/// The newest release, as listed in a signed `latest.json`.
class ReleaseList {
  const ReleaseList({required this.version, required this.notesUrl, required this.published, required this.files});

  final String version;
  final Uri notesUrl;
  final String published;
  final Map<PackageKey, ReleaseDownload> files;
}

const _repo = 'https://github.com/Soliman-Elhassanein/canvelis';
final _version = RegExp(r'^\d+\.\d+\.\d+$');
final _sha256 = RegExp(r'^[0-9a-f]{64}$');

/// Reads `latest.json` bytes whose signature has already been checked. Returns null when any rule in
/// the release-list contract fails, so a bad list is ignored whole. Downloads must sit under the
/// release's own GitHub folder, or under [testDownloadBase] in a test build.
ReleaseList? parseReleaseList(List<int> verifiedBytes, {String? testDownloadBase}) {
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(verifiedBytes));
  } on FormatException {
    return null;
  }
  if (json is! Map<String, Object?> || json['schema'] != 1) return null;
  final version = json['version'];
  if (version is! String || !_version.hasMatch(version)) return null;
  final notes = json['notesUrl'];
  if (notes != '$_repo/releases/tag/v$version') return null;
  final rawFiles = json['files'];
  if (rawFiles is! Map<String, Object?> || rawFiles.isEmpty) return null;
  final prefix = testDownloadBase ?? '$_repo/releases/download/v$version/';
  final byWireName = {for (final key in PackageKey.values) key.wireName: key};
  final files = <PackageKey, ReleaseDownload>{};
  for (final MapEntry(:key, :value) in rawFiles.entries) {
    final packageKey = byWireName[key];
    if (packageKey == null) continue;
    if (value is! Map<String, Object?>) return null;
    final url = value['url'], size = value['size'], sha = value['sha256'];
    if (url is! String || !url.startsWith(prefix) || url.length == prefix.length || url.contains('..')) return null;
    if (size is! int || size <= 0) return null;
    if (sha is! String || !_sha256.hasMatch(sha)) return null;
    files[packageKey] = ReleaseDownload(url: Uri.parse(url), size: size, sha256: sha);
  }
  if (files.isEmpty) return null;
  final published = json['published'];
  return ReleaseList(
    version: version,
    notesUrl: Uri.parse(notes as String),
    published: published is String ? published : '',
    files: Map.unmodifiable(files),
  );
}

/// -1, 0 or 1 as [a] is older, the same as, or newer than [b]. Throws [FormatException] for anything
/// but `major.minor.patch`.
int compareVersions(String a, String b) {
  List<int> parts(String v) {
    if (!_version.hasMatch(v)) throw FormatException('Not a version: $v');
    return v.split('.').map(int.parse).toList();
  }

  final (x, y) = (parts(a), parts(b));
  for (var i = 0; i < 3; i++) {
    if (x[i] != y[i]) return x[i] < y[i] ? -1 : 1;
  }
  return 0;
}
