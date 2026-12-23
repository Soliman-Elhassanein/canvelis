import 'dart:io';

final testPdfium = Directory('build/native_assets/${Platform.operatingSystem}')
    .listSync()
    .map((file) => File(file.path).absolute.path)
    .singleWhere((path) => path.contains('pdfium'));
