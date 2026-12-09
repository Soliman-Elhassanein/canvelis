import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final _privateReference = RegExp(r'\b(SC|FR)-\d{3}\b|research R\d|specs/\d{3}-|\bprivate/');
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
        reason: 'This repo is public; spec IDs, research notes and private/ paths stay in the private repo. '
            'Say what the code needs in plain words instead.');
  });
}
