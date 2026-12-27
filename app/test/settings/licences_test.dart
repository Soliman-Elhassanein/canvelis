import 'dart:convert';
import 'dart:io';

import 'package:canvelis/licences.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('every locked crate, font and bundled native component has a licence', () async {
    final covered = <String>{};
    final notices = await rootBundle.load('NOTICES.Z');
    final text = utf8.decode(gzip.decode(Uint8List.sublistView(notices)));
    for (final section in text.split('\n${'-' * 80}\n')) {
      final split = section.indexOf('\n\n');
      if (split > 0 && section.substring(split).trim().isNotEmpty) {
        covered.addAll(section.substring(0, split).split('\n'));
      }
    }
    await for (final entry in bundledLicences()) {
      expect(entry.paragraphs.map((p) => p.text).join().trim(), isNotEmpty);
      covered.addAll(entry.packages);
    }
    final lock = File('rust/Cargo.lock').readAsStringSync();
    final crates = RegExp(r'name = "([^"]+)"\nversion = "([^"]+)"').allMatches(lock);
    expect(crates, isNotEmpty);
    expect(covered, containsAll(<String>{
      for (final crate in crates) '${crate[1]} ${crate[2]}',
      for (final font in Directory('assets/fonts').listSync().where((f) => f.path.endsWith('.ttf')))
        font.uri.pathSegments.last.split('-').first,
      'PDFium',
      'Chromium Embedded Framework',
      'webview_windows',
      'flutter',
      'pdfium_dart',
      if (!const bool.fromEnvironment('GOOGLE_PLAY')) ...['EasyList', 'EasyPrivacy', 'Brave Shorts'],
    }));
  });
}
