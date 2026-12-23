import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

import '../app/pdf_layout.dart';
import '../app/pdf_pages.dart';
import 'pdf_engine.dart';
import 'pdf_worker.dart';

typedef PdfContents = ({PdfBook book, List<PdfPageSize> sizes});
typedef PdfRasterArea = ({int page, int pageWidth, int pageHeight, int left, int top, int width, int height});

const _keptPages = 4;

class _OpenDocument {
  _OpenDocument(this.document);

  final pdf.FPDF_DOCUMENT document;
  final _pages = <int, pdf.FPDF_PAGE>{};

  pdf.FPDF_PAGE page(int index) {
    final page = _pages.remove(index) ?? loadPdfPage(document, index);
    _pages[index] = page;
    if (_pages.length > _keptPages) pdfium.FPDF_ClosePage(_pages.remove(_pages.keys.first)!);
    return page;
  }

  void close() {
    _pages.values.forEach(pdfium.FPDF_ClosePage);
    _pages.clear();
    pdfium.FPDF_CloseDocument(document);
  }
}

final _open = <String, _OpenDocument>{};

_OpenDocument _documentAt(String path) =>
    _open[path] ?? (throw const PdfSaveFailed(PdfSaveProblem.cannotOpen, 'not open'));

T _asked<T>(T Function() work) {
  try {
    return work();
  } on PdfSaveFailed catch (error) {
    if (error.cause == pdf.FPDF_ERR_PASSWORD) throw const PdfNeedsPassword();
    if (error.cause == pdf.FPDF_ERR_FILE) throw const PdfMissing();
    rethrow;
  }
}

Future<PdfBook> readPdfBook(String path) =>
    PdfWorker.shared.run(() => _asked(() => withDocument(path, null, _bookOf)));

Future<PdfContents> openPdf(String path, {String? password}) => PdfWorker.shared.run(() => _asked(() {
  _open.remove(path)?.close();
  final document = openDocument(path, password);
  _open[path] = _OpenDocument(document);
  return (book: _bookOf(document), sizes: _sizesOf(document));
}));

Future<void> closePdf(String path) => PdfWorker.shared.run(() => _open.remove(path)?.close());

Future<Uint8List> renderPdf(String path, PdfRasterArea area, {bool Function()? wanted}) async {
  final pixels = await PdfWorker.shared.run(() => _render(path, area), wanted: wanted);
  return pixels.materialize().asUint8List();
}

PdfBook _bookOf(pdf.FPDF_DOCUMENT document) => (
  pageCount: pdfium.FPDF_GetPageCount(document),
  headings: _headings(document),
);

List<PdfPageSize> _sizesOf(pdf.FPDF_DOCUMENT document) => using((arena) {
  final size = arena<pdf.FS_SIZEF>();
  return [
    for (var page = 0; page < pdfium.FPDF_GetPageCount(document); page++)
      pdfium.FPDF_GetPageSizeByIndexF(document, page, size) == 0
          ? (width: 612, height: 792)
          : (width: size.ref.width, height: size.ref.height),
  ];
});

TransferableTypedData _render(String path, PdfRasterArea area) => using((arena) {
  final page = _documentAt(path).page(area.page);
  final stride = area.width * 4;
  final bytes = stride * area.height;
  final pixels = arena<Uint8>(bytes);
  pixels.asTypedList(bytes).fillRange(0, bytes, 0xFF);
  final bitmap = pdfium.FPDFBitmap_CreateEx(area.width, area.height, pdf.FPDFBitmap_BGRA, pixels.cast(), stride);
  if (bitmap == nullptr) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen, 'no bitmap');
  pdfium
    ..FPDF_RenderPageBitmap(
        bitmap, page, -area.left, -area.top, area.pageWidth, area.pageHeight, 0, pdf.FPDF_ANNOT)
    ..FPDFBitmap_Destroy(bitmap);
  return TransferableTypedData.fromList([pixels.asTypedList(bytes)]);
});

const _mostHeadings = 5000;
const _deepestHeading = 16;

List<PdfHeading> _headings(pdf.FPDF_DOCUMENT document) => using((arena) {
  final headings = <PdfHeading>[];
  final seen = <int>{};
  void read(pdf.FPDF_BOOKMARK parent, int depth) {
    var bookmark = pdfium.FPDFBookmark_GetFirstChild(document, parent);
    while (bookmark != nullptr && headings.length < _mostHeadings && seen.add(bookmark.address)) {
      final (page, midPage) = _placeOf(document, bookmark, arena);
      headings.add((depth: depth, title: _titleOf(bookmark), page: page, midPage: midPage));
      if (depth < _deepestHeading) read(bookmark, depth + 1);
      bookmark = pdfium.FPDFBookmark_GetNextSibling(document, bookmark);
    }
  }

  read(nullptr, 0);
  return headings;
});

String _titleOf(pdf.FPDF_BOOKMARK bookmark) => using((arena) {
  final size = pdfium.FPDFBookmark_GetTitle(bookmark, nullptr, 0);
  if (size < 2) return '';
  final title = arena<Uint8>(size);
  pdfium.FPDFBookmark_GetTitle(bookmark, title.cast(), size);
  return title.cast<Utf16>().toDartString(length: size ~/ 2 - 1);
});

(int?, bool) _placeOf(pdf.FPDF_DOCUMENT document, pdf.FPDF_BOOKMARK bookmark, Allocator arena) {
  var target = pdfium.FPDFBookmark_GetDest(document, bookmark);
  if (target == nullptr) {
    final action = pdfium.FPDFBookmark_GetAction(bookmark);
    if (action == nullptr || pdfium.FPDFAction_GetType(action) != pdf.PDFACTION_GOTO) return (null, false);
    target = pdfium.FPDFAction_GetDest(document, action);
    if (target == nullptr) return (null, false);
  }
  final page = pdfium.FPDFDest_GetDestPageIndex(document, target);
  if (page < 0) return (null, false);
  final has = arena<pdf.FPDF_BOOL>(3);
  final at = arena<pdf.FS_FLOAT>(3);
  final size = arena<pdf.FS_SIZEF>();
  final known = pdfium.FPDFDest_GetLocationInPage(target, has, has + 1, has + 2, at, at + 1, at + 2) != 0 &&
      has[1] != 0 &&
      pdfium.FPDF_GetPageSizeByIndexF(document, page, size) != 0;
  return (page, known && at[1] < size.ref.height * 2 / 3);
}
