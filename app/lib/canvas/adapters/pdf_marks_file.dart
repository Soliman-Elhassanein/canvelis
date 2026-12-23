import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

import '../app/pdf_appendix.dart';
import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import 'pdf_annotations.dart';
import 'pdf_engine.dart';

typedef PdfStamp = ({int length, DateTime modified});

PdfStamp pdfStamp(String path) {
  final stat = File(path).statSync();
  if (stat.type != FileSystemEntityType.file) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
  return (length: stat.size, modified: stat.modified);
}

PdfStamp savePdfMarks(
  String path,
  List<PdfChange> changes, {
  required PdfStamp expected,
  String? password,
}) {
  final Uint8List appendix;
  final int pageCount;
  try {
    if (pdfStamp(path) != expected) throw const PdfSaveFailed(PdfSaveProblem.changedElsewhere);
    (appendix, pageCount) = _appendixFor(path, changes, expected.length, password);
  } on PdfCannotAppend catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotAppend, error);
  } on FormatException catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotAppend, error);
  } on FileSystemException catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotOpen, error);
  }
  if (appendix.isEmpty) return expected;
  if (pdfStamp(path) != expected) throw const PdfSaveFailed(PdfSaveProblem.changedElsewhere);
  try {
    final file = File(path).openSync(mode: FileMode.append);
    try {
      try {
        file
          ..writeFromSync(appendix)
          ..flushSync();
        _check(path, changes, pageCount, password);
      } catch (_) {
        file
          ..truncateSync(expected.length)
          ..flushSync();
        rethrow;
      }
    } finally {
      file.closeSync();
    }
  } on FileSystemException catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotWrite, error);
  }
  return pdfStamp(path);
}

(Uint8List, int) _appendixFor(String path, List<PdfChange> changes, int length, String? password) {
  final original = File(path).openSync();
  try {
    return withDocument(path, password, (document) {
      final pages = <int, pdf.FPDF_PAGE>{};
      try {
        for (final change in changes) {
          pages.putIfAbsent(change.page, () => loadPdfPage(document, change.page));
        }
        pages.values.forEach(_drawOnce);
        _loadForm(document);
        final before = _newBytes(document, length);
        for (final change in changes) {
          applyPdfChange(pages[change.page]!, change);
        }
        pages.values.forEach(_drawOnce);
        final appendix = pdfAppendix(
          originalLength: length,
          readOriginal: (start, end) => (original..setPositionSync(start)).readSync(end - start),
          inflate: zlib.decode,
          before: before,
          after: _newBytes(document, length),
        );
        return (appendix, pdfium.FPDF_GetPageCount(document));
      } finally {
        pages.values.forEach(pdfium.FPDF_ClosePage);
      }
    });
  } finally {
    original.closeSync();
  }
}

void _check(String path, List<PdfChange> changes, int pageCount, String? password) {
  final present = {
    for (final change in changes)
      (change.page, change.mark.id): change is AddPdfMark,
  };
  withDocument(path, password, (document) {
    if (pdfium.FPDF_GetPageCount(document) != pageCount) throw const PdfSaveFailed(PdfSaveProblem.cannotAppend);
    for (final MapEntry(key: (page, id), value: expected) in present.entries) {
      final loaded = loadPdfPage(document, page);
      try {
        if ((indexOfPdfMark(loaded, id) != null) != expected) throw const PdfSaveFailed(PdfSaveProblem.cannotAppend);
      } finally {
        pdfium.FPDF_ClosePage(loaded);
      }
    }
  });
}

void _drawOnce(pdf.FPDF_PAGE page) {
  final bitmap = pdfium.FPDFBitmap_Create(1, 1, 0);
  pdfium
    ..FPDF_RenderPageBitmap(bitmap, page, 0, 0, 1, 1, 0, pdf.FPDF_ANNOT)
    ..FPDFBitmap_Destroy(bitmap);
}

void _loadForm(pdf.FPDF_DOCUMENT document) => pdfium.FPDF_GetFormType(document);

Uint8List _newBytes(pdf.FPDF_DOCUMENT document, int skip) => using((arena) {
  final bytes = BytesBuilder();
  var seen = 0;
  int write(Pointer<pdf.FPDF_FILEWRITE> _, Pointer<Void> data, int size) {
    final from = math.min(math.max(skip - seen, 0), size);
    if (from < size) bytes.add(data.cast<Uint8>().asTypedList(size).sublist(from));
    seen += size;
    return 1;
  }

  final callback = NativeCallable<Int Function(Pointer<pdf.FPDF_FILEWRITE>, Pointer<Void>, UnsignedLong)>
      .isolateLocal(write, exceptionalReturn: 0);
  try {
    final writer = arena<pdf.FPDF_FILEWRITE>();
    writer.ref
      ..version = 1
      ..WriteBlock = callback.nativeFunction;
    if (pdfium.FPDF_SaveAsCopy(document, writer, pdf.FPDF_INCREMENTAL) == 0) {
      throw const PdfCannotAppend('the engine could not save');
    }
    return bytes.takeBytes();
  } finally {
    callback.close();
  }
});
