import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

enum PdfSaveProblem { cannotOpen, changedElsewhere, cannotAppend, markRefused, cannotWrite }

class PdfSaveFailed implements Exception {
  const PdfSaveFailed(this.problem, [this.cause]);

  final PdfSaveProblem problem;
  final Object? cause;

  @override
  String toString() => 'PdfSaveFailed: ${problem.name}${cause == null ? '' : ' ($cause)'}';
}

String? pdfiumPath;

final pdfium = pdf.getPdfium(modulePath: pdfiumPath)..FPDF_InitLibrary();

pdf.FPDF_DOCUMENT openDocument(String path, String? password) => using((arena) {
  final document = pdfium.FPDF_LoadDocument(
    path.toNativeUtf8(allocator: arena).cast(),
    password == null ? nullptr : password.toNativeUtf8(allocator: arena).cast(),
  );
  if (document == nullptr) throw PdfSaveFailed(PdfSaveProblem.cannotOpen, pdfium.FPDF_GetLastError());
  return document;
});

T withDocument<T>(String path, String? password, T Function(pdf.FPDF_DOCUMENT) use) {
  final document = openDocument(path, password);
  try {
    return use(document);
  } finally {
    pdfium.FPDF_CloseDocument(document);
  }
}

pdf.FPDF_PAGE loadPdfPage(pdf.FPDF_DOCUMENT document, int index) {
  final page = pdfium.FPDF_LoadPage(document, index);
  if (page == nullptr) throw PdfSaveFailed(PdfSaveProblem.markRefused, 'no page $index');
  return page;
}
