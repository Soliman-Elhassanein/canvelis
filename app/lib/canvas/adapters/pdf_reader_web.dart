import 'dart:typed_data';

import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import '../app/pdf_text.dart';

typedef PdfRasterArea = ({int page, int pageWidth, int pageHeight, int left, int top, int width, int height});

Never _missing() => throw UnsupportedError('PDF files are not available on the web');

Future<void> snapshotPdf(String path, String target, PdfStamp expected, {required bool Function() wanted}) async => _missing();
Future<PdfStamp?> recoveryStamp(String path) async => _missing();
bool publishPdfCopy(String staged, String target) => _missing();
Future<PdfBook> readPdfBook(String path, {String? password}) async => _missing();
Future<PdfContents> openPdf(String path, {String? password, bool portable = false, Object? owner}) async => _missing();
Future<void> closePdf(String path, {Object? owner}) async {}
Future<Uint8List> renderPdf(String path, PdfRasterArea area, {bool Function()? wanted, bool overlayNotes = false}) async => _missing();
Future<PdfPageText> readPdfText(String path, int page) async => _missing();
Future<List<PdfMatch>> searchPdf(String path, String typed, List<int> pages, {bool Function()? wanted}) async => _missing();
Future<List<List<PdfLink>>> readPdfLinks(String path, List<int> pages, {bool Function()? wanted}) async =>
    _missing();
Future<List<List<PdfMark>>> readPdfMarks(String path, List<int> pages, {bool patient = false, bool Function()? wanted}) async =>
    _missing();
Future<void> changePdf(String path, List<PdfChange> changes) async => _missing();
Future<PdfStamp> savePdf(String path, List<PdfChange> changes, {Object? owner}) async => _missing();
Stream<String> libraryPdfPages(String path, {bool portable = false}) => _missing();

Object? pdfSelectionRevision(String path) => null;
Future<bool Function()?> preparePdfSelection(String path, PdfStamp expected, {required bool Function() wanted}) async => null;
Future<PdfPageText?> plainPdfText(String path, int page, {bool Function()? wanted}) async => null;
