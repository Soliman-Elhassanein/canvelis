import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../hook/build.dart';

void main() {
  test('every engine Canvelis can be built with has a pinned hash', () {
    for (final (os, architectures) in [
      (OS.android, [Architecture.arm, Architecture.arm64, Architecture.x64]),
      (OS.linux, [Architecture.arm64, Architecture.x64]),
      (OS.macOS, [Architecture.arm64, Architecture.x64]),
      (OS.windows, [Architecture.arm64, Architecture.x64]),
    ]) {
      for (final architecture in architectures) {
        expect(pdfiumHashes, contains(pdfiumLibrary(Uri.directory('/a/b/'), os, architecture).target));
      }
    }
  });

  test('a changed or missing engine stops the build', () {
    final folder = Directory.systemTemp.createTempSync('canvelis-pdfium');
    addTearDown(() => folder.deleteSync(recursive: true));
    final library = File('${folder.path}/libpdfium.so');
    expect(() => checkPdfium(library, 'linux-x64'), throwsStateError);
    library.writeAsStringSync('not PDFium');
    expect(() => checkPdfium(library, 'linux-x64'), throwsStateError);
  });
}
