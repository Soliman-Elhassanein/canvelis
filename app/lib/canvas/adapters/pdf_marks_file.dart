import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

import '../../pdf_links.dart';
import '../app/pdf_appendix.dart';
import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import 'pdf_annotations.dart';
import 'pdf_digest.dart';
import 'pdf_engine.dart';

class PdfFileView {
  PdfFileView._(this.document, this._release);

  final pdf.FPDF_DOCUMENT document;
  final void Function() _release;

  factory PdfFileView(RandomAccessFile source, int length, String? password, [List<int> tail = const []]) {
    int read(Pointer<Void> _, int start, Pointer<UnsignedChar> buffer, int count) {
      final target = buffer.cast<Uint8>().asTypedList(count);
      final original = (length - start).clamp(0, count);
      if (original > 0) {
        source.setPositionSync(start);
        if (source.readIntoSync(target, 0, original) != original) return 0;
      }
      if (original < count) target.setRange(original, count, tail, start + original - length);
      return 1;
    }

    final callback = NativeCallable<Int Function(Pointer<Void>, UnsignedLong, Pointer<UnsignedChar>, UnsignedLong)>
        .isolateLocal(read, exceptionalReturn: 0);
    final access = calloc<pdf.FPDF_FILEACCESS>();
    access.ref
      ..m_FileLen = length + tail.length
      ..m_GetBlock = callback.nativeFunction;
    void release() {
      callback.close();
      calloc.free(access);
    }
    try {
      return PdfFileView._(openCustomDocument(access, password), release);
    } catch (_) {
      release();
      rethrow;
    }
  }

  void close() {
    pdfium.FPDF_CloseDocument(document);
    _release();
  }
}

T _withView<T>(RandomAccessFile file, int length, String? password, T Function(pdf.FPDF_DOCUMENT) use,
    {List<int> tail = const []}) {
  final view = PdfFileView(file, length, password, tail);
  try {
    return use(view.document);
  } finally {
    view.close();
  }
}

String _prefixDigest(RandomAccessFile file, int length, PdfDigest? next, {RandomAccessFile? snapshot}) => using((arena) {
  final digest = pdfDigest(arena);
  final buffer = Uint8List(math.min(length, 256 * 1024));
  file.setPositionSync(0);
  var remaining = length;
  while (remaining > 0) {
    final count = file.readIntoSync(buffer, 0, math.min(remaining, buffer.length));
    if (count == 0) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
    final chunk = Uint8List.sublistView(buffer, 0, count);
    digest.add(chunk);
    next?.add(chunk);
    snapshot?.writeFromSync(chunk);
    remaining -= count;
  }
  return digest.finish();
});

PdfStamp pdfHandleStamp(String path, RandomAccessFile file, {PdfDigest? next, RandomAccessFile? snapshot, int? maxLength}) {
  final stat = File(path).statSync();
  if ((maxLength != null && stat.size > maxLength) ||
      stat.type != FileSystemEntityType.file ||
      file.lengthSync() != stat.size) {
    throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
  }
  final digest = _prefixDigest(file, stat.size, next, snapshot: snapshot);
  _checkVersion(path, file, stat);
  return (length: stat.size, modified: stat.modified, digest: digest);
}

PdfStamp pdfStamp(String path, {int? maxLength}) {
  try {
    final file = File(path).openSync();
    try {
      return pdfHandleStamp(path, file, maxLength: maxLength);
    } finally {
      file.closeSync();
    }
  } on FileSystemException catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotOpen, error);
  }
}

void _checkVersion(String path, RandomAccessFile file, FileStat before) {
  final stat = File(path).statSync();
  if (stat.size != before.size || stat.modified != before.modified || stat.changed != before.changed ||
      stat.mode != before.mode || file.lengthSync() != before.size) {
    throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
  }
}

bool _recovering = false;

PdfStamp? _rollback(String path, RandomAccessFile file, PdfStamp original, Uint8List appendix, FileStat Function() checkAccess) {
  final end = file.positionSync();
  final written = end - original.length;
  if (written <= 0 || written > appendix.length || file.lengthSync() != end) return null;
  final before = checkAccess();
  if (before.size != end || _prefixDigest(file, original.length, null) != original.digest) return null;
  final buffer = Uint8List(math.min(written, 64 * 1024));
  var offset = 0;
  while (offset < written) {
    final count = file.readIntoSync(buffer, 0, math.min(written - offset, buffer.length));
    if (count == 0) return null;
    for (var i = 0; i < count; i++) {
      if (buffer[i] != appendix[offset + i]) return null;
    }
    offset += count;
  }
  checkAccess();
  _checkVersion(path, file, before);
  file
    ..truncateSync(original.length)
    ..flushSync();
  final restored = checkAccess();
  if (restored.size != original.length || file.lengthSync() != original.length) return null;
  return (length: original.length, modified: restored.modified, digest: original.digest);
}

PdfStamp savePdfMarks(
  String path,
  List<PdfChange> changes, {
  required PdfStamp expected,
  String? password,
  bool portable = false,
}) {
  if (_recovering) throw const PdfSaveFailed(PdfSaveProblem.cannotWrite);
  FileStat checkAccess() {
    if (portable && !PdfLinks.regularFile(path)) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
    final stat = File(path).statSync();
    if (stat.type != FileSystemEntityType.file) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
    if (stat.mode & 0x92 == 0) throw const PdfSaveFailed(PdfSaveProblem.cannotWrite);
    return stat;
  }

  final before = checkAccess();
  try {
    final file = File(path).openSync(mode: FileMode.append);
    try {
      checkAccess();
      file.lockSync();
      return using((arena) {
        final next = pdfDigest(arena);
        final current = pdfHandleStamp(path, file, next: next);
        if (current != expected) throw PdfSaveFailed.changed(current);
        final (appendix, pageCount) = pdfRevision(file, changes, expected.length, password);
        if (appendix.isEmpty) return expected;
        _check(file, expected.length, appendix, changes, pageCount, password);
        next.add(appendix);
        final digest = next.finish();
        checkAccess();
        _checkVersion(path, file, before);
        final length = expected.length + appendix.length;
        file.setPositionSync(expected.length);
        try {
          file
            ..writeFromSync(appendix)
            ..flushSync();
          final saved = File(path).statSync();
          if (file.positionSync() != length || file.lengthSync() != length || saved.size != length) {
            throw const PdfSaveFailed(PdfSaveProblem.cannotWrite);
          }
          return (length: length, modified: saved.modified, digest: digest);
        } catch (error) {
          _recovering = true;
          try {
            final restored = _rollback(path, file, expected, appendix, checkAccess);
            if (restored != null) throw PdfSaveFailed.rolledBack(restored, error);
          } finally {
            _recovering = false;
          }
          rethrow;
        }
      });
    } finally {
      file.closeSync();
    }
  } on PdfCannotAppend catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotAppend, error);
  } on FormatException catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotAppend, error);
  } on FileSystemException catch (error) {
    throw PdfSaveFailed(PdfSaveProblem.cannotWrite, error);
  }
}

(Uint8List, int) pdfRevision(RandomAccessFile original, List<PdfChange> changes, int length, String? password) =>
    _withView(original, length, password, (document) {
      final pages = <int, pdf.FPDF_PAGE>{};
      try {
        for (final change in changes) {
          pages.putIfAbsent(change.page, () => loadPdfPage(document, change.page));
        }
        final edits = changes.where((change) => change.mark.origin == null).toList();
        pages.values.forEach(pdfium.FPDFPage_GetAnnotCount);
        if (edits.isNotEmpty) {
          pages.values.forEach(_drawOnce);
          _loadForm(document);
        }
        final before = pdfSnapshot(document, length);
        for (final change in edits) {
          applyPdfChange(pages[change.page]!, change);
        }
        if (edits.isNotEmpty) pages.values.forEach(_drawOnce);
        final appendix = pdfAppendix(
          originalLength: length,
          readOriginal: (start, end) => (original..setPositionSync(start)).readSync(end - start),
          inflate: zlib.decode,
          before: before,
          changes: changes,
          after: edits.isEmpty ? before : pdfSnapshot(document, length),
        );
        return (appendix, pdfium.FPDF_GetPageCount(document));
      } finally {
        pages.values.forEach(pdfium.FPDF_ClosePage);
      }
    });

void _check(RandomAccessFile file, int length, Uint8List appendix, List<PdfChange> changes, int pageCount, String? password) {
  final present = {
    for (final change in changes)
      if (change.mark.origin == null) (change.page, change.mark.id): change is AddPdfMark,
  };
  _withView(file, length, password, (document) {
    if (pdfium.FPDF_GetPageCount(document) != pageCount) throw const PdfSaveFailed(PdfSaveProblem.cannotAppend);
    final references = <(int, int), bool>{};
    for (final change in changes) {
      if (change.mark.origin case final origin?) {
        final page = loadPdfPage(document, change.page);
        pdfium.FPDFPage_GetAnnotCount(page);
        pdfium.FPDF_ClosePage(page);
        for (final ref in origin.group) {
          references[(origin.page, ref)] = change is AddPdfMark;
        }
      }
    }
    if (references.isNotEmpty) {
      final total = length + appendix.length;
      final saved = PdfReferences(pdfSnapshot(document, total), total);
      for (final MapEntry(key: (page, ref), value: expected) in references.entries) {
        if (saved.contains(page, ref) != expected) throw const PdfSaveFailed(PdfSaveProblem.cannotAppend);
      }
    }
    for (final MapEntry(key: (page, id), value: expected) in present.entries) {
      final loaded = loadPdfPage(document, page);
      try {
        if ((indexOfPdfMark(loaded, id) != null) != expected) throw const PdfSaveFailed(PdfSaveProblem.cannotAppend);
      } finally {
        pdfium.FPDF_ClosePage(loaded);
      }
    }
  }, tail: appendix);
}

void _drawOnce(pdf.FPDF_PAGE page) {
  final bitmap = pdfium.FPDFBitmap_Create(1, 1, 0);
  pdfium
    ..FPDF_RenderPageBitmap(bitmap, page, 0, 0, 1, 1, 0, pdf.FPDF_ANNOT)
    ..FPDFBitmap_Destroy(bitmap);
}

void _loadForm(pdf.FPDF_DOCUMENT document) => pdfium.FPDF_GetFormType(document);

Uint8List pdfSnapshot(pdf.FPDF_DOCUMENT document, int skip) => using((arena) {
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
