import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_dart/pdfium_dart.dart' as pdf;

import '../app/pdf_appendix.dart';
import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';

enum PdfSaveProblem { cannotOpen, changedElsewhere, cannotAppend, markRefused, cannotWrite }

class PdfSaveFailed implements Exception {
  const PdfSaveFailed(this.problem, [this.cause]);

  final PdfSaveProblem problem;
  final Object? cause;

  @override
  String toString() => 'PdfSaveFailed: ${problem.name}${cause == null ? '' : ' ($cause)'}';
}

typedef PdfStamp = ({int length, DateTime modified});

PdfStamp pdfStamp(String path) {
  final stat = File(path).statSync();
  if (stat.type != FileSystemEntityType.file) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
  return (length: stat.size, modified: stat.modified);
}

String? pdfiumPath;

final _pdfium = pdf.getPdfium(modulePath: pdfiumPath)..FPDF_InitLibrary();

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

Future<PdfBook> readPdfBook(String path) {
  final library = pdfiumPath;
  return Isolate.run(() {
    pdfiumPath = library;
    try {
      return _withDocument(path, null, (document) => (
        pageCount: _pdfium.FPDF_GetPageCount(document),
        headings: _headings(document),
      ));
    } on PdfSaveFailed catch (error) {
      if (error.cause == pdf.FPDF_ERR_PASSWORD) throw const PdfNeedsPassword();
      rethrow;
    }
  });
}

const _mostHeadings = 5000;
const _deepestHeading = 16;

List<PdfHeading> _headings(pdf.FPDF_DOCUMENT document) => using((arena) {
  final headings = <PdfHeading>[];
  final seen = <int>{};
  void read(pdf.FPDF_BOOKMARK parent, int depth) {
    var bookmark = _pdfium.FPDFBookmark_GetFirstChild(document, parent);
    while (bookmark != nullptr && headings.length < _mostHeadings && seen.add(bookmark.address)) {
      final (page, midPage) = _placeOf(document, bookmark, arena);
      headings.add((depth: depth, title: _titleOf(bookmark), page: page, midPage: midPage));
      if (depth < _deepestHeading) read(bookmark, depth + 1);
      bookmark = _pdfium.FPDFBookmark_GetNextSibling(document, bookmark);
    }
  }

  read(nullptr, 0);
  return headings;
});

String _titleOf(pdf.FPDF_BOOKMARK bookmark) => using((arena) {
  final size = _pdfium.FPDFBookmark_GetTitle(bookmark, nullptr, 0);
  if (size < 2) return '';
  final title = arena<Uint8>(size);
  _pdfium.FPDFBookmark_GetTitle(bookmark, title.cast(), size);
  return title.cast<Utf16>().toDartString(length: size ~/ 2 - 1);
});

(int?, bool) _placeOf(pdf.FPDF_DOCUMENT document, pdf.FPDF_BOOKMARK bookmark, Allocator arena) {
  var target = _pdfium.FPDFBookmark_GetDest(document, bookmark);
  if (target == nullptr) {
    final action = _pdfium.FPDFBookmark_GetAction(bookmark);
    if (action == nullptr || _pdfium.FPDFAction_GetType(action) != pdf.PDFACTION_GOTO) return (null, false);
    target = _pdfium.FPDFAction_GetDest(document, action);
    if (target == nullptr) return (null, false);
  }
  final page = _pdfium.FPDFDest_GetDestPageIndex(document, target);
  if (page < 0) return (null, false);
  final has = arena<pdf.FPDF_BOOL>(3);
  final at = arena<pdf.FS_FLOAT>(3);
  final size = arena<pdf.FS_SIZEF>();
  final known = _pdfium.FPDFDest_GetLocationInPage(target, has, has + 1, has + 2, at, at + 1, at + 2) != 0 &&
      has[1] != 0 &&
      _pdfium.FPDF_GetPageSizeByIndexF(document, page, size) != 0;
  return (page, known && at[1] < size.ref.height * 2 / 3);
}

(Uint8List, int) _appendixFor(String path, List<PdfChange> changes, int length, String? password) {
  final original = File(path).openSync();
  try {
    return _withDocument(path, password, (document) {
      final pages = <int, pdf.FPDF_PAGE>{};
      try {
        for (final change in changes) {
          pages.putIfAbsent(change.page, () => _loadPage(document, change.page));
        }
        pages.values.forEach(_drawOnce);
        _loadForm(document);
        final before = _newBytes(document, length);
        for (final change in changes) {
          _apply(pages[change.page]!, change);
        }
        pages.values.forEach(_drawOnce);
        final appendix = pdfAppendix(
          originalLength: length,
          readOriginal: (start, end) => (original..setPositionSync(start)).readSync(end - start),
          inflate: zlib.decode,
          before: before,
          after: _newBytes(document, length),
        );
        return (appendix, _pdfium.FPDF_GetPageCount(document));
      } finally {
        pages.values.forEach(_pdfium.FPDF_ClosePage);
      }
    });
  } finally {
    original.closeSync();
  }
}

void _check(String path, List<PdfChange> changes, int pageCount, String? password) {
  final present = {
    for (final change in changes)
      (change.page, switch (change) { AddPdfMark(:final mark) => mark.id, RemovePdfMark(:final id) => id }):
          change is AddPdfMark,
  };
  _withDocument(path, password, (document) {
    if (_pdfium.FPDF_GetPageCount(document) != pageCount) throw const PdfSaveFailed(PdfSaveProblem.cannotAppend);
    for (final MapEntry(key: (page, id), value: expected) in present.entries) {
      final loaded = _loadPage(document, page);
      try {
        if ((_indexOf(loaded, id) != null) != expected) throw const PdfSaveFailed(PdfSaveProblem.cannotAppend);
      } finally {
        _pdfium.FPDF_ClosePage(loaded);
      }
    }
  });
}

T _withDocument<T>(String path, String? password, T Function(pdf.FPDF_DOCUMENT) use) => using((arena) {
  final document = _pdfium.FPDF_LoadDocument(
    path.toNativeUtf8(allocator: arena).cast(),
    password == null ? nullptr : password.toNativeUtf8(allocator: arena).cast(),
  );
  if (document == nullptr) throw PdfSaveFailed(PdfSaveProblem.cannotOpen, _pdfium.FPDF_GetLastError());
  try {
    return use(document);
  } finally {
    _pdfium.FPDF_CloseDocument(document);
  }
});

pdf.FPDF_PAGE _loadPage(pdf.FPDF_DOCUMENT document, int index) {
  final page = _pdfium.FPDF_LoadPage(document, index);
  if (page == nullptr) throw PdfSaveFailed(PdfSaveProblem.markRefused, 'no page $index');
  return page;
}

void _drawOnce(pdf.FPDF_PAGE page) {
  final bitmap = _pdfium.FPDFBitmap_Create(1, 1, 0);
  _pdfium
    ..FPDF_RenderPageBitmap(bitmap, page, 0, 0, 1, 1, 0, pdf.FPDF_ANNOT)
    ..FPDFBitmap_Destroy(bitmap);
}

void _loadForm(pdf.FPDF_DOCUMENT document) => _pdfium.FPDF_GetFormType(document);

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
    if (_pdfium.FPDF_SaveAsCopy(document, writer, pdf.FPDF_INCREMENTAL) == 0) {
      throw const PdfCannotAppend('the engine could not save');
    }
    return bytes.takeBytes();
  } finally {
    callback.close();
  }
});

int? _indexOf(pdf.FPDF_PAGE page, String id) => using((arena) {
  final key = 'NM'.toNativeUtf8(allocator: arena).cast<Char>();
  final units = id.length + 1;
  final value = arena<UnsignedShort>(units);
  for (var i = 0; i < _pdfium.FPDFPage_GetAnnotCount(page); i++) {
    final mark = _pdfium.FPDFPage_GetAnnot(page, i);
    final size = _pdfium.FPDFAnnot_GetStringValue(mark, key, value, units * 2);
    _pdfium.FPDFPage_CloseAnnot(mark);
    if (size == units * 2 && value.cast<Utf16>().toDartString(length: id.length) == id) return i;
  }
  return null;
});

void _apply(pdf.FPDF_PAGE page, PdfChange change) {
  switch (change) {
    case AddPdfMark(:final mark):
      _add(page, mark);
    case RemovePdfMark(:final id):
      final index = _indexOf(page, id);
      if (index == null || _pdfium.FPDFPage_RemoveAnnot(page, index) == 0) {
        throw PdfSaveFailed(PdfSaveProblem.markRefused, 'no mark $id');
      }
  }
}

const _noteSide = 20.0;

void _add(pdf.FPDF_PAGE page, PdfMark mark) => using((arena) {
  final subtype = switch (mark) {
    PdfTextMark(kind: PdfTextMarkKind.highlight) => pdf.FPDF_ANNOT_HIGHLIGHT,
    PdfTextMark(kind: PdfTextMarkKind.underline) => pdf.FPDF_ANNOT_UNDERLINE,
    PdfTextMark(kind: PdfTextMarkKind.strikeOut) => pdf.FPDF_ANNOT_STRIKEOUT,
    PdfInkMark() => pdf.FPDF_ANNOT_INK,
    PdfNoteMark() => pdf.FPDF_ANNOT_TEXT,
  };
  final annotation = _pdfium.FPDFPage_CreateAnnot(page, subtype);
  if (annotation == nullptr) throw PdfSaveFailed(PdfSaveProblem.markRefused, mark.id);
  void need(int accepted) {
    if (accepted == 0) throw PdfSaveFailed(PdfSaveProblem.markRefused, mark.id);
  }

  void text(String key, String value) => need(_pdfium.FPDFAnnot_SetStringValue(
    annotation,
    key.toNativeUtf8(allocator: arena).cast(),
    value.toNativeUtf16(allocator: arena).cast(),
  ));

  void bounds(PdfBox box) {
    final rect = arena<pdf.FS_RECTF>();
    rect.ref
      ..left = box.left
      ..top = box.top
      ..right = box.right
      ..bottom = box.bottom;
    need(_pdfium.FPDFAnnot_SetRect(annotation, rect));
  }

  try {
    final color = mark.color;
    need(_pdfium.FPDFAnnot_SetColor(annotation, pdf.FPDFANNOT_COLORTYPE.FPDFANNOT_COLORTYPE_Color,
        color >> 16 & 0xFF, color >> 8 & 0xFF, color & 0xFF, color >> 24 & 0xFF));
    need(_pdfium.FPDFAnnot_SetFlags(annotation, pdf.FPDF_ANNOT_FLAG_PRINT));
    text('NM', mark.id);
    switch (mark) {
      case PdfTextMark(:final lines):
        for (final line in lines) {
          final quad = arena<pdf.FS_QUADPOINTSF>();
          quad.ref
            ..x1 = line.left
            ..y1 = line.top
            ..x2 = line.right
            ..y2 = line.top
            ..x3 = line.left
            ..y3 = line.bottom
            ..x4 = line.right
            ..y4 = line.bottom;
          need(_pdfium.FPDFAnnot_AppendAttachmentPoints(annotation, quad));
        }
        bounds(_around([for (final l in lines) ...[(x: l.left, y: l.top), (x: l.right, y: l.bottom)]], 0));
      case PdfInkMark(:final strokes, :final width):
        bounds(_around(strokes.expand((stroke) => stroke), width));
        need(_pdfium.FPDFAnnot_SetBorder(annotation, 0, 0, width));
        for (final stroke in strokes) {
          final points = arena<pdf.FS_POINTF>(stroke.length);
          for (final (i, point) in stroke.indexed) {
            (points + i).ref
              ..x = point.x
              ..y = point.y;
          }
          if (_pdfium.FPDFAnnot_AddInkStroke(annotation, points, stroke.length) < 0) need(0);
        }
        need(_pdfium.FPDFAnnot_SetAP(annotation, pdf.FPDF_ANNOT_APPEARANCEMODE_NORMAL,
            _inkDrawing(mark).toNativeUtf16(allocator: arena).cast()));
      case PdfNoteMark(:final at, text: final note):
        bounds((left: at.x, top: at.y, right: at.x + _noteSide, bottom: at.y - _noteSide));
        text('Contents', note);
    }
  } finally {
    _pdfium.FPDFPage_CloseAnnot(annotation);
  }
});

PdfBox _around(Iterable<PdfPoint> points, double margin) => (
  left: points.map((p) => p.x).reduce(math.min) - margin,
  top: points.map((p) => p.y).reduce(math.max) + margin,
  right: points.map((p) => p.x).reduce(math.max) + margin,
  bottom: points.map((p) => p.y).reduce(math.min) - margin,
);

String _inkDrawing(PdfInkMark mark) {
  String n(double value) => value.toStringAsFixed(3);
  final rgb = [16, 8, 0].map((shift) => n((mark.color >> shift & 0xFF) / 255)).join(' ');
  final lines = [
    for (final stroke in mark.strokes)
      [
        '${n(stroke.first.x)} ${n(stroke.first.y)} m',
        for (final p in stroke.length == 1 ? stroke : stroke.skip(1)) '${n(p.x)} ${n(p.y)} l',
      ].join(' '),
  ];
  return '$rgb RG ${n(mark.width)} w 1 J 1 j ${lines.join(' ')} S';
}
