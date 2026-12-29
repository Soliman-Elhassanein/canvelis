import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

import '../../storage_access.dart' show storageAccessChannel;
import '../app/pdf_appendix.dart';
import '../app/pdf_layout.dart';
import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import '../app/pdf_text.dart';
import 'pdf_annotations.dart';
import 'pdf_engine.dart';
import 'pdf_marks_file.dart';
import 'pdf_worker.dart';

typedef PdfRasterArea = ({int page, int pageWidth, int pageHeight, int left, int top, int width, int height});

const _keptPages = 4;

int _pageRenders = 0;

Future<int> pdfPageRenderCount() => PdfWorker.shared.run(() => _pageRenders);

class _OpenDocument {
  _OpenDocument(this.file, this.document, this.password, this.stamp) : length = stamp.length;

  final String file;
  pdf.FPDF_DOCUMENT document;
  final String? password;
  PdfStamp stamp;
  int length;
  final _pages = <int, pdf.FPDF_PAGE>{};
  final _folded = <int, String>{};

  pdf.FPDF_PAGE page(int index) {
    final page = _pages.remove(index) ?? loadPdfPage(document, index);
    _pages[index] = page;
    if (_pages.length > _keptPages) pdfium.FPDF_ClosePage(_pages.remove(_pages.keys.first)!);
    return page;
  }

  var pending = <PdfChange>[];
  void Function()? _release;

  void refresh() {
    if (pdfStamp(file) != stamp) throw const PdfSaveFailed(PdfSaveProblem.changedElsewhere);
    final (tail, _) = pdfRevision(file, pending, stamp.length, password);
    final source = File(file).openSync();
    final length = stamp.length;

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
      source.closeSync();
    }
    final next = using((arena) => pdfium.FPDF_LoadCustomDocument(access,
        password == null ? nullptr : password!.toNativeUtf8(allocator: arena).cast()));
    if (next == nullptr) {
      release();
      throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
    }
    close();
    this.length = length + tail.length;
    document = next;
    _release = release;
  }

  void close() {
    _pages.values.forEach(pdfium.FPDF_ClosePage);
    _pages.clear();
    pdfium.FPDF_CloseDocument(document);
    _release?.call();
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

Future<PdfBook> readPdfBook(String path, {String? password}) =>
    PdfWorker.shared.run(() => _asked(() => withDocument(path, password, _bookOf)));


Future<PdfContents> openPdf(String path, {String? password}) async {
  final uri = path.startsWith('content://');
  final file = uri ? await storageAccessChannel.invokeMethod<String>('openPdf', path) : path;
  if (file == null) throw const PdfMissing();
  try {
    return await PdfWorker.shared.run(() => _asked(() {
      _open.remove(path)?.close();
      final document = openDocument(file, password);
      final stamp = pdfStamp(file);
      _open[path] = _OpenDocument(file, document, password, stamp);
      final readOnly = !uri && File(file).statSync().mode & 0x92 == 0 || pdfium.FPDF_GetDocPermissions(document) & 32 == 0;
      return (book: _bookOf(document), sizes: _sizesOf(document), readOnly: readOnly);
    }));
  } catch (_) {
    if (uri) await storageAccessChannel.invokeMethod<void>('closePdf', file);
    rethrow;
  }
}

Future<void> closePdf(String path) async {
  final file = await PdfWorker.shared.run(() {
    final open = _open.remove(path);
    open?.close();
    return open?.file;
  });
  if (file != null && path.startsWith('content://')) await storageAccessChannel.invokeMethod<void>('closePdf', file);
}

Future<Uint8List> renderPdf(String path, PdfRasterArea area, {bool Function()? wanted, bool overlayNotes = false}) async {
  final pixels = await PdfWorker.shared.run(() => _render(path, area, overlayNotes: overlayNotes), wanted: wanted);
  return pixels.materialize().asUint8List();
}

Future<PdfPageText> readPdfText(String path, int page) =>
    PdfWorker.shared.run(() => _textOf(_documentAt(path).page(page)));

Future<List<PdfMatch>> searchPdf(String path, String typed, List<int> pages, {bool Function()? wanted}) =>
    PdfWorker.shared.run(() => _search(_documentAt(path), typed, pages), patient: true, wanted: wanted);

Future<List<List<PdfLink>>> readPdfLinks(String path, List<int> pages, {bool Function()? wanted}) =>
    PdfWorker.shared.run(() {
      final open = _documentAt(path);
      return [for (final page in pages) _linksOn(open.document, open.page(page))];
    }, wanted: wanted);

List<PdfLink> _linksOn(pdf.FPDF_DOCUMENT document, pdf.FPDF_PAGE page) => using((arena) {
  final links = <PdfLink>[];
  final index = arena<Int>();
  final link = arena<pdf.FPDF_LINK>();
  final box = arena<pdf.FS_RECTF>();
  late final frame = PdfFrame.of(page);
  while (pdfium.FPDFLink_Enumerate(page, index, link) != 0) {
    if (pdfium.FPDFLink_GetAnnotRect(link.value, box) == 0) continue;
    final bounds = frame.partOf(box.ref.left, box.ref.top, box.ref.right, box.ref.bottom);
    var dest = pdfium.FPDFLink_GetDest(document, link.value);
    if (dest == nullptr) {
      final action = pdfium.FPDFLink_GetAction(link.value);
      if (action == nullptr) continue;
      final type = pdfium.FPDFAction_GetType(action);
      if (type == pdf.PDFACTION_URI) {
        final address = _address(document, action);
        if (address != null) links.add((bounds: bounds, page: null, address: address));
        continue;
      }
      if (type != pdf.PDFACTION_GOTO) continue;
      dest = pdfium.FPDFAction_GetDest(document, action);
      if (dest == nullptr) continue;
    }
    final target = pdfium.FPDFDest_GetDestPageIndex(document, dest);
    if (target >= 0) links.add((bounds: bounds, page: target, address: null));
  }
  return links;
});

Uri? _address(pdf.FPDF_DOCUMENT document, pdf.FPDF_ACTION action) => using((arena) {
  final length = pdfium.FPDFAction_GetURIPath(document, action, nullptr, 0);
  if (length <= 1 || length > 65536) return null;
  final bytes = arena<Uint8>(length);
  if (pdfium.FPDFAction_GetURIPath(document, action, bytes.cast(), length) != length) return null;
  try {
    final uri = Uri.tryParse(bytes.cast<Utf8>().toDartString(length: length - 1));
    return switch (uri?.scheme) {
      'http' || 'https' when uri!.host.isNotEmpty => uri,
      'mailto' => uri,
      _ => null,
    };
  } on FormatException {
    return null;
  }
});

Future<List<List<PdfMark>>> readPdfMarks(String path, List<int> pages, {bool patient = false, bool Function()? wanted}) =>
    PdfWorker.shared.run(() {
      final open = _documentAt(path);
      return [
        for (final page in pages)
          pdfMarksOn(open.page(page), () => _textOf(open.page(page)), () {
            final length = open.length;
            return PdfReferences(pdfSnapshot(open.document, length), length);
          }, page),
      ];
    }, patient: patient, wanted: wanted);

Future<void> changePdf(String path, List<PdfChange> changes) => PdfWorker.shared.run(() {
  final open = _documentAt(path);
  open.pending = netChanges([...open.pending, ...changes]);
  if (changes.any((change) => change.mark.origin != null)) return open.refresh();
  for (final change in changes) {
    applyPdfChange(open.page(change.page), change);
  }
});

Future<void> savePdf(String path, List<PdfChange> changes) => PdfWorker.shared.run(() {
  final open = _documentAt(path);
  open.stamp = savePdfMarks(open.file, changes, expected: open.stamp, password: open.password);
  open.pending.removeRange(0, math.min(open.pending.length, changes.length));
});

PdfBook _bookOf(pdf.FPDF_DOCUMENT document) => (
  pageCount: pdfium.FPDF_GetPageCount(document),
  headings: _headings(document),
  signed: pdfium.FPDF_GetSignatureCount(document) > 0,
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

TransferableTypedData _render(String path, PdfRasterArea area, {required bool overlayNotes}) => using((arena) {
  final page = _documentAt(path).page(area.page);
  final stride = area.width * 4;
  final bytes = stride * area.height;
  final pixels = arena<Uint8>(bytes);
  pixels.asTypedList(bytes).fillRange(0, bytes, 0xFF);
  final bitmap = pdfium.FPDFBitmap_CreateEx(area.width, area.height, pdf.FPDFBitmap_BGRA, pixels.cast(), stride);
  if (bitmap == nullptr) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen, 'no bitmap');
  void draw() {
    if (const bool.fromEnvironment('PDF_RASTER_BENCH')) _pageRenders++;
    pdfium.FPDF_RenderPageBitmap(
        bitmap, page, -area.left, -area.top, area.pageWidth, area.pageHeight, 0, pdf.FPDF_ANNOT);
  }
  try {
    if (overlayNotes) {
      withoutPdfNotes(page, draw);
    } else {
      draw();
    }
  } finally {
    pdfium.FPDFBitmap_Destroy(bitmap);
  }
  return TransferableTypedData.fromList([pixels.asTypedList(bytes)]);
});

List<PdfMatch> _search(_OpenDocument open, String typed, List<int> pages) {
  final query = pdfQuery(typed);
  if (query == null) return const [];
  final matches = <PdfMatch>[];
  for (final page in pages) {
    PdfPageText? text;
    final folded = open._folded[page] ??= (text = _textOf(open.page(page))).folded;
    for (final hit in query.allMatches(folded)) {
      final span = (first: hit.start, count: hit.end - hit.start);
      matches.add((
        page: page,
        first: span.first,
        count: span.count,
        lines: (text ??= _textOf(open.page(page))).linesOf(span),
      ));
    }
  }
  return matches;
}

PdfPageText _textOf(pdf.FPDF_PAGE page, {bool geometry = true}) => using((arena) {
  final text = pdfium.FPDFText_LoadPage(page);
  if (text == nullptr) return PdfPageText(Uint32List(0), Float32List(0));
  try {
    final frame = PdfFrame.of(page);
    final count = math.max(0, pdfium.FPDFText_CountChars(text));
    final chars = Uint32List(count);
    final boxes = Float32List(geometry ? count * 4 : 0);
    final box = arena<pdf.FS_RECTF>();
    for (var i = 0; i < count; i++) {
      chars[i] = pdfium.FPDFText_GetUnicode(text, i);
      if (!geometry || pdfium.FPDFText_GetLooseCharBox(text, i, box) == 0) continue;
      final part = frame.partOf(box.ref.left, box.ref.top, box.ref.right, box.ref.bottom);
      boxes[i * 4] = part.left;
      boxes[i * 4 + 1] = part.top;
      boxes[i * 4 + 2] = part.right;
      boxes[i * 4 + 3] = part.bottom;
    }
    return PdfPageText(chars, boxes, turned: frame.turned);
  } finally {
    pdfium.FPDFText_ClosePage(text);
  }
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

final _libraryBooks = <int, pdf.FPDF_DOCUMENT>{};
int _nextBook = 0;

Future<(int, int)> _startBook(String path) => PdfWorker.shared.run(() {
  final doc = openDocument(path, null);
  final id = _nextBook++;
  _libraryBooks[id] = doc;
  return (id, pdfium.FPDF_GetPageCount(doc));
}, patient: true);

Future<String> _readPage(int id, int page) => PdfWorker.shared.run(() {
  final handle = loadPdfPage(_libraryBooks[id]!, page);
  try {
    final text = _textOf(handle, geometry: false);
    return text.textOf((first: 0, count: text.length)).replaceAll(RegExp(r'\s+'), ' ');
  } finally {
    pdfium.FPDF_ClosePage(handle);
  }
}, patient: true);

Future<void> _endBook(int id) => PdfWorker.shared.run(() => pdfium.FPDF_CloseDocument(_libraryBooks.remove(id)!));

Stream<String> libraryPdfPages(String path) async* {
  const batchSize = 16;
  var page = 0;
  int? total;
  while (total == null || page < total) {
    final (id, count) = await _startBook(path);
    try {
      total ??= count;
      if (count != total) throw FileSystemException('File changed', path);
      final end = math.min(page + batchSize, count);
      while (page < end) {
        yield await _readPage(id, page++);
      }
    } finally {
      await _endBook(id);
    }
  }
}
