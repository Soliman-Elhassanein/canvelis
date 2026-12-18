import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final _privateReference = RegExp(r'\b(SC|FR)-\d{3}\b|research R\d|specs/\d{3}-|\bprivate/');
final _namedRouteContext = RegExp(r'builder: \((\w+Context)\b');
const _binary = {'.png', '.ico', '.ttf', '.otf', '.woff', '.woff2', '.jpg', '.cnvl'};

List<String> _trackedFiles() {
  final result = Process.runSync('git', ['ls-files'], workingDirectory: '..');
  return (result.stdout as String)
      .split('\n')
      .where((path) => path.isNotEmpty && !_binary.any(path.endsWith))
      .map((path) => '../$path')
      .where((path) => FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.file)
      .toList();
}

void main() {
  test('autosave leaves canvas bytes in Rust', () {
    for (final path in ['lib/canvas_session.dart', 'lib/local_store.dart']) {
      final source = File(path).readAsStringSync();
      expect(source, isNot(contains('saveDocument')), reason: path);
      expect(source, contains('core.saveCanvas('), reason: path);
    }
  });

  test('public files never cite the private specs, research or docs', () {
    final hits = <String>[];
    for (final path in _trackedFiles()) {
      final String text;
      try {
        text = File(path).readAsStringSync();
      } on FileSystemException {
        continue;
      }
      for (final (i, line) in text.split('\n').indexed) {
        if (_privateReference.hasMatch(line)) hits.add('${path.substring(3)}:${i + 1}: ${line.trim()}');
      }
    }
    expect(hits, isEmpty,
        reason: 'This repo is public; spec IDs, research notes and paths into the private repo stay there. '
            'Say what the code needs in plain words instead.');
  });

  test('route, dialog and sheet builders name their context `context`', () {
    final hits = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.path.contains('/src/rust/')) continue;
      for (final (i, line) in file.readAsLinesSync().indexed) {
        final match = _namedRouteContext.firstMatch(line);
        if (match != null) hits.add('${file.path}:${i + 1}: ${line.trim()}');
      }
    }
    expect(hits, isEmpty,
        reason: "Naming a builder's parameter `context` hides the caller's context, so the route's theme, "
            'Navigator and size are the only ones in reach. A caller context used inside a builder is '
            'deactivated once the caller rebuilds.');
  });

  test('update test hooks stay out of release builds', () {
    final hits = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.path.contains('/src/rust/')) continue;
      if (file.path.endsWith('lib/updates/update_source.dart')) continue;
      for (final (i, line) in file.readAsLinesSync().indexed) {
        if (line.contains('CANVELIS_UPDATE_PUBKEY') || line.contains('updateVerifySignatureWithKey')) {
          hits.add('${file.path}:${i + 1}: ${line.trim()}');
        }
      }
    }
    expect(hits, isEmpty,
        reason: 'Only lib/updates/update_source.dart may reach the test signing key; '
            'everything else checks signatures through verifyReleaseSignature.');
    final release = File('../.github/workflows/release.yml').readAsStringSync();
    expect(release, isNot(contains('CANVELIS_UPDATE_TEST')),
        reason: 'Release builds must never turn on the update test source or its test key.');
    expect(release, isNot(contains('update-test')),
        reason: 'Release builds must never build the core with the update-test feature.');
  });

  test('run records export only from buttons that release builds leave out', () {
    final hits = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') || file.path.endsWith('lib/records.dart')) continue;
      final lines = file.readAsLinesSync();
      for (final (i, line) in lines.indexed) {
        if (!RegExp(r'records\??\.export\(').hasMatch(line)) continue;
        final guard = lines.sublist(i < 3 ? 0 : i - 3, i + 1).join('\n');
        if (!guard.contains('kReleaseMode ? null')) hits.add('${file.path}:${i + 1}: ${line.trim()}');
      }
    }
    expect(hits, isEmpty,
        reason: 'Run records are a developer tool. Pass their export callback as '
            '`kReleaseMode ? null : () => ...` so release builds show no button for it.');
  });
}
