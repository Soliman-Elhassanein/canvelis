import 'dart:typed_data';

import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import '../app/pdf_text.dart';

typedef PdfRasterArea = ({int page, int pageWidth, int pageHeight, int left, int top, int width, int height});

Never _missing() => throw UnsupportedError('PDF files are not available on the web');

Future<PdfBook> readPdfBook(String path, {String? password}) async => _missing();
Future<PdfContents> openPdf(String path, {String? password}) async => _missing();
Future<void> closePdf(String path) async {}
Future<Uint8List> renderPdf(String path, PdfRasterArea area, {bool Function()? wanted, bool overlayNotes = false}) async => _missing();
Future<PdfPageText> readPdfText(String path, int page) async => _missing();
Future<List<PdfMatch>> searchPdf(String path, String typed, List<int> pages, {bool Function()? wanted}) async => _missing();
Future<List<List<PdfLink>>> readPdfLinks(String path, List<int> pages, {bool Function()? wanted}) async =>
    _missing();
Future<List<List<PdfMark>>> readPdfMarks(String path, List<int> pages, {bool patient = false, bool Function()? wanted}) async =>
    _missing();
Future<void> changePdf(String path, List<PdfChange> changes) async => _missing();
Future<void> savePdf(String path, List<PdfChange> changes) async => _missing();
Stream<String> libraryPdfPages(String path) => _missing();
