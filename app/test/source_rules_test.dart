import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final _privateReference = RegExp(r'\b(SC|FR)-\d{3}\b|research R\d|specs/\d{3}-|\bprivate/');
final _namedRouteContext = RegExp(r'builder: \((\w+Context)\b');
final _libraryRawPathOp = RegExp(r'''Platform\.pathSeparator|\.lastIndexOf\(['"]\/['"]\)''');
const _libraryPathFiles = [
  'lib/canvas_folder.dart',
  'lib/trash_store.dart',
  'lib/main.dart',
  'lib/previews.dart',
  'lib/screens/canvases.dart',
  'lib/screens/folder_picker.dart',
  'lib/screens/trash.dart',
  'lib/screens/canvas_commands.dart',
];
const _binary = {'.png', '.ico', '.ttf', '.otf', '.woff', '.woff2', '.jpg', '.cnvl', '.pdf'};

List<String> _libraryPathErrors(Map<String, String> sources) => [
  for (final MapEntry(key: path, value: text) in sources.entries)
    for (final (i, line) in text.split('\n').indexed)
      if (_libraryRawPathOp.hasMatch(line)) '$path:${i + 1}: ${line.trim()}',
];

List<String> _trackedFiles() {
  final result = Process.runSync('git', ['ls-files'], workingDirectory: '..');
  return (result.stdout as String)
      .split('\n')
      .where((path) => !path.startsWith('app/vendor/wgpu-hal/'))
      .where((path) => !(path.startsWith('app/rust/lists/') && path.endsWith('.txt')))
      .where((path) => path.isNotEmpty && !_binary.any(path.endsWith))
      .map((path) => '../$path')
      .where((path) => FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.file)
      .toList();
}

const _plainLibraries = {
  'dart:async', 'dart:collection', 'dart:convert', 'dart:io', 'dart:math', 'dart:typed_data',
  'package:fake_async/fake_async.dart', 'package:test/test.dart',
};

List<String> _outsideLibraries(String entry) {
  final directive = RegExp(r"^(?:import|export) '([^']+)'", multiLine: true);
  final seen = <String>{};
  final outside = <String>[];
  void visit(String path) {
    if (!seen.add(path)) return;
    for (final match in directive.allMatches(File(path).readAsStringSync())) {
      final uri = match[1]!;
      if (uri.startsWith('package:canvelis/')) {
        visit('lib/${uri.substring('package:canvelis/'.length)}');
      } else if (uri.startsWith('package:') || uri.startsWith('dart:')) {
        outside.add('$path: $uri');
      } else {
        visit(Uri.file(path).resolve(uri).toFilePath());
      }
    }
  }
  visit(entry);
  return outside;
}

void main() {
  test('the controller replay and autosave tests stay plain Dart, off Flutter and the Rust library', () {
    final outside = _outsideLibraries('test/canvas/app/canvas_controller_test.dart');
    expect(outside.where((line) => !_plainLibraries.contains(line.split(': ').last)), isEmpty);
    expect(outside, contains('test/support/controller_replay.dart: package:fake_async/fake_async.dart'));
    expect(_outsideLibraries('test/support/recording_engine.dart'), contains(contains('package:flutter/')),
        reason: 'the check sees a Flutter import where there is one');
  });

  test('autosave leaves canvas bytes in Rust', () {
    const path = 'lib/canvas/adapters/file_store.dart';
    final source = File(path).readAsStringSync();
    expect(source, isNot(contains('saveDocument')), reason: path);
    expect(source, contains('core.saveCanvas('), reason: path);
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

  test('library files use LibraryPaths instead of raw path separators or slash splitting', () {
    final errors = _libraryPathErrors({
      for (final file in Directory('lib/screens/canvases').listSync().whereType<File>())
        if (file.path.endsWith('.dart')) file.path: file.readAsStringSync(),
      for (final path in _libraryPathFiles) path: File(path).readAsStringSync(),
    });
    expect(errors, isEmpty,
        reason: 'Library code must go through lib/library_paths.dart so Windows and POSIX paths both work. '
            'Replace Platform.pathSeparator and lastIndexOf(\'/\') with LibraryPaths.');
    expect(
      _libraryPathErrors({
        'lib/sample.dart': "final name = path.split(Platform.pathSeparator).last;\n"
            "final cut = path.lastIndexOf('/');\n",
      }),
      [
        'lib/sample.dart:1: final name = path.split(Platform.pathSeparator).last;',
        "lib/sample.dart:2: final cut = path.lastIndexOf('/');",
      ],
    );
  });
}
