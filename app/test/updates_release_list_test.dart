import 'dart:convert';

import 'package:canvelis/updates/release_list.dart';
import 'package:flutter_test/flutter_test.dart';

const _prefix = 'https://github.com/Soliman-Elhassanein/canvelis/releases/download/v0.3.0/';
final _sha = 'a' * 64;

Map<String, Object?> _good() => {
  'schema': 1,
  'version': '0.3.0',
  'published': '2026-12-20',
  'notesUrl': 'https://github.com/Soliman-Elhassanein/canvelis/releases/tag/v0.3.0',
  'files': {
    'linux-appimage': {'url': '${_prefix}Canvelis-x86_64.AppImage', 'size': 120, 'sha256': _sha},
    'windows-installer': {'url': '${_prefix}canvelis-0.3.0-windows-x64-setup.exe', 'size': 99, 'sha256': _sha},
  },
};

ReleaseList? _parse(Map<String, Object?> json) => parseReleaseList(utf8.encode(jsonEncode(json)));

Map<String, Object?> _withFile(String key, Map<String, Object?> file) =>
    _good()..['files'] = {key: file};

void main() {
  test('a good list parses with every download', () {
    final list = _parse(_good())!;
    expect(list.version, '0.3.0');
    expect(list.files.keys, containsAll([PackageKey.linuxAppImage, PackageKey.windowsInstaller]));
    expect(list.files[PackageKey.linuxAppImage]!.size, 120);
    expect(list.notesUrl.path, endsWith('/releases/tag/v0.3.0'));
  });

  test('downloads for packages this app does not know are skipped, not fatal', () {
    final json = _good();
    (json['files']! as Map)['macos-universal'] = {'url': '${_prefix}x.zip', 'size': 1, 'sha256': _sha};
    expect(_parse(json)!.files, hasLength(2));
  });

  final bad = <String, Map<String, Object?>>{
    'schema 2': _good()..['schema'] = 2,
    'missing schema': _good()..remove('schema'),
    'version with a v': _good()..['version'] = 'v0.3.0',
    'two-part version': _good()..['version'] = '0.3',
    'version with a suffix': _good()..['version'] = '0.3.0-beta',
    'notes on another tag': _good()..['notesUrl'] = 'https://github.com/Soliman-Elhassanein/canvelis/releases/tag/v0.2.0',
    'empty files': _good()..['files'] = <String, Object?>{},
    'only unknown files': _good()..['files'] = {'pdp-11': {'url': '${_prefix}x', 'size': 1, 'sha256': _sha}},
    'url on another repo': _withFile('linux-deb', {'url': 'https://github.com/evil/canvelis/releases/download/v0.3.0/x.deb', 'size': 1, 'sha256': _sha}),
    'url on another tag': _withFile('linux-deb', {'url': 'https://github.com/Soliman-Elhassanein/canvelis/releases/download/v0.2.0/x.deb', 'size': 1, 'sha256': _sha}),
    'url over http': _withFile('linux-deb', {'url': 'http://github.com/Soliman-Elhassanein/canvelis/releases/download/v0.3.0/x.deb', 'size': 1, 'sha256': _sha}),
    'url climbing out': _withFile('linux-deb', {'url': '$_prefix../v0.2.0/x.deb', 'size': 1, 'sha256': _sha}),
    'url with no file': _withFile('linux-deb', {'url': _prefix, 'size': 1, 'sha256': _sha}),
    'size zero': _withFile('linux-deb', {'url': '${_prefix}x.deb', 'size': 0, 'sha256': _sha}),
    'size as text': _withFile('linux-deb', {'url': '${_prefix}x.deb', 'size': '1', 'sha256': _sha}),
    'uppercase hash': _withFile('linux-deb', {'url': '${_prefix}x.deb', 'size': 1, 'sha256': 'A' * 64}),
    'short hash': _withFile('linux-deb', {'url': '${_prefix}x.deb', 'size': 1, 'sha256': 'a' * 63}),
    'file not an object': _withFile('linux-deb', {'url': 3}),
  };
  for (final MapEntry(:key, :value) in bad.entries) {
    test('a list with $key is refused whole', () => expect(_parse(value), isNull));
  }

  test('bytes that are not JSON, or not an object, are refused', () {
    expect(parseReleaseList(utf8.encode('{not json')), isNull);
    expect(parseReleaseList(utf8.encode('[1,2]')), isNull);
    expect(parseReleaseList([0xff, 0xfe]), isNull);
  });

  test('a test build may download from its own test folder, and only from there', () {
    final local = _withFile('linux-deb', {'url': 'http://127.0.0.1:8787/x.deb', 'size': 1, 'sha256': _sha});
    expect(_parse(local), isNull, reason: 'release builds only take GitHub links');
    expect(parseReleaseList(utf8.encode(jsonEncode(local)), testDownloadBase: 'http://127.0.0.1:8787/'), isNotNull);
    expect(parseReleaseList(utf8.encode(jsonEncode(_good())), testDownloadBase: 'http://127.0.0.1:8787/'), isNull,
        reason: 'a test build does not also accept GitHub links');
  });

  test('versions compare by number, not by text', () {
    expect(compareVersions('0.10.0', '0.9.9'), 1);
    expect(compareVersions('1.0.0', '1.0.0'), 0);
    expect(compareVersions('0.2.9', '0.3.0'), -1);
    for (final bad in ['', '1.0', 'v1.0.0', '1.0.0.0', '1.a.0']) {
      expect(() => compareVersions(bad, '1.0.0'), throwsFormatException, reason: bad);
    }
  });
}
