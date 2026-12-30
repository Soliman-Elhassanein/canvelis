import 'dart:ffi';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import '../app/pdf_text.dart';

String? pdfiumPath;

final pdfium = pdf.getPdfium(modulePath: pdfiumPath)..FPDF_InitLibrary();

pdf.FPDF_DOCUMENT openDocument(String path, String? password) => using((arena) {
  final document = pdfium.FPDF_LoadDocument(
    path.toNativeUtf8(allocator: arena).cast(),
    password == null ? nullptr : password.toNativeUtf8(allocator: arena).cast(),
  );
  return _loadedDocument(document);
});

pdf.FPDF_DOCUMENT openCustomDocument(Pointer<pdf.FPDF_FILEACCESS> access, String? password) => using((arena) {
  final document = pdfium.FPDF_LoadCustomDocument(access,
      password == null ? nullptr : password.toNativeUtf8(allocator: arena).cast());
  return _loadedDocument(document);
});

pdf.FPDF_DOCUMENT _loadedDocument(pdf.FPDF_DOCUMENT document) {
  if (document == nullptr) throw PdfSaveFailed(PdfSaveProblem.cannotOpen, pdfium.FPDF_GetLastError());
  return document;
}

T withDocument<T>(String path, String? password, T Function(pdf.FPDF_DOCUMENT) use) {
  final document = openDocument(path, password);
  try {
    return use(document);
  } finally {
    pdfium.FPDF_CloseDocument(document);
  }
}

const _finePage = 1 << 20;

class PdfFrame {
  PdfFrame._(this._a, this._b, this._c, this._d, this._e, this._f);

  factory PdfFrame.of(pdf.FPDF_PAGE page) => using((arena) {
    final x = arena<Int>();
    final y = arena<Int>();
    (double, double) at(double left, double up) {
      pdfium.FPDF_PageToDevice(page, 0, 0, _finePage, _finePage, 0, left, up, x, y);
      return (x.value / _finePage, y.value / _finePage);
    }

    const far = 500.0;
    final (e, f) = at(0, 0);
    final (ax, ay) = at(far, 0);
    final (bx, by) = at(0, far);
    return PdfFrame._((ax - e) / far, (ay - f) / far, (bx - e) / far, (by - f) / far, e, f);
  });

  final double _a, _b, _c, _d, _e, _f;

  bool get upright => _a > 0 && _d < 0 && !turned;

  bool get turned => _a.abs() < _b.abs();

  PdfPoint shown(double x, double y) => (x: _a * x + _c * y + _e, y: _b * x + _d * y + _f);

  PdfPoint stored(PdfPoint at) {
    final (x, y) = (at.x - _e, at.y - _f);
    final scale = _a * _d - _b * _c;
    return (x: (_d * x - _c * y) / scale, y: (_a * y - _b * x) / scale);
  }

  PdfPart partOf(double left, double top, double right, double bottom) {
    final a = shown(left, top);
    final b = shown(right, bottom);
    return (left: math.min(a.x, b.x), top: math.min(a.y, b.y), right: math.max(a.x, b.x), bottom: math.max(a.y, b.y));
  }
}

pdf.FPDF_PAGE loadPdfPage(pdf.FPDF_DOCUMENT document, int index) {
  final page = pdfium.FPDF_LoadPage(document, index);
  if (page == nullptr) throw PdfSaveFailed(PdfSaveProblem.markRefused, 'no page $index');
  return page;
}
