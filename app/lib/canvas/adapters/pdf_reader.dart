import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_flutter/pdfium_flutter.dart' as pdf;

import '../../pdf_links.dart';
import '../../storage_access.dart' show storageAccessChannel;
import '../app/pdf_appendix.dart';
import '../app/pdf_layout.dart';
import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import '../app/pdf_text.dart';
import 'pdf_annotations.dart';
import 'pdf_digest.dart';
import 'pdf_engine.dart';
import 'pdf_marks_file.dart';
import 'pdf_worker.dart';

typedef PdfRasterArea = ({int page, int pageWidth, int pageHeight, int left, int top, int width, int height});

const _keptPages = 4;

int _pageRenders = 0;

Future<int> pdfPageRenderCount() => PdfWorker.shared.run(() => _pageRenders);

Future<void> snapshotPdf(String path, String target, PdfStamp expected, {required bool Function() wanted}) => PdfWorker.shared.run(() {
  if (!PdfLinks.regularFile(path)) throw const PdfMissing();
  final source = File(path).openSync();
  try {
    if (!PdfLinks.regularFile(path)) throw const PdfMissing();
    final stat = File(path).statSync();
    if (stat.size != expected.length || stat.modified != expected.modified) throw const PdfMissing();
    final output = File(target).openSync(mode: FileMode.write);
    try {
      if (pdfHandleStamp(path, source, snapshot: output) != expected || !PdfLinks.regularFile(path)) {
        throw const PdfMissing();
      }
    } finally {
      output.closeSync();
    }
  } finally {
    source.closeSync();
  }
}, wanted: wanted);

Future<PdfStamp?> recoveryStamp(String path) => PdfWorker.shared.run(() {
  if (!PdfLinks.regularFile(path)) throw const PdfMissing();
  final RandomAccessFile file;
  try {
    file = File(path).openSync(mode: FileMode.append);
  } on FileSystemException {
    return null;
  }
  try {
    final stamp = pdfHandleStamp(path, file);
    if (!PdfLinks.regularFile(path)) throw const PdfMissing();
    return stamp;
  } finally {
    file.closeSync();
  }
});

bool publishPdfCopy(String staged, String target) => using((arena) {
  if (Platform.isWindows) {
    final move = DynamicLibrary.open('kernel32.dll').lookupFunction<Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
        int Function(Pointer<Utf16>, Pointer<Utf16>)>('MoveFileW');
    return move(staged.toNativeUtf16(allocator: arena), target.toNativeUtf16(allocator: arena)) != 0;
  }
  final system = DynamicLibrary.process();
  final from = staged.toNativeUtf8(allocator: arena);
  final to = target.toNativeUtf8(allocator: arena);
  if (Platform.isMacOS || Platform.isIOS) {
    const exclusive = 4;
    final rename = system.lookupFunction<Int Function(Pointer<Utf8>, Pointer<Utf8>, Uint32),
        int Function(Pointer<Utf8>, Pointer<Utf8>, int)>('renamex_np');
    return rename(from, to, exclusive) == 0;
  }
  if (system.providesSymbol('renameat2')) {
    const currentDirectory = -100;
    const noReplace = 1;
    final rename = system.lookupFunction<Int Function(Int, Pointer<Utf8>, Int, Pointer<Utf8>, Uint32),
        int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int)>('renameat2');
    if (rename(currentDirectory, from, currentDirectory, to, noReplace) == 0) return true;
  }
  final link = system.lookupFunction<Int Function(Pointer<Utf8>, Pointer<Utf8>), int Function(Pointer<Utf8>, Pointer<Utf8>)>('link');
  if (link(from, to) != 0) return false;
  if (FileSystemEntity.identicalSync(staged, target)) File(staged).deleteSync();
  return true;
});

class _OpenDocument {
  _OpenDocument(this.file, this.source, this.view, this.password, this.stamp, this.portable) : length = stamp.length;

  final String file;
  final RandomAccessFile source;
  PdfFileView view;
  pdf.FPDF_DOCUMENT get document => view.document;
  final String? password;
  final bool portable;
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

  void checkFile() {
    if (portable && !PdfLinks.regularFile(file)) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
  }

  void refresh() {
    checkFile();
    final current = pdfHandleStamp(file, source);
    if (current != stamp) throw PdfSaveFailed.changed(current);
    final (tail, _) = pdfRevision(source, pending, stamp.length, password);
    final next = PdfFileView(source, stamp.length, password, tail);
    _closeView();
    length = stamp.length + tail.length;
    view = next;
  }

  void _closeView() {
    _pages.values.forEach(pdfium.FPDF_ClosePage);
    _pages.clear();
    view.close();
  }

  void close() {
    _closeView();
    source.closeSync();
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

final _owners = <String, ({Object? owner, Object request, Object revision})>{};

Future<PdfContents> openPdf(String path, {String? password, bool portable = false, Object? owner}) async {
  final request = Object();
  final previous = _owners[path];
  _owners[path] = (owner: owner, request: request, revision: Object());
  final uri = path.startsWith('content://');
  String? descriptor;
  try {
    if (previous != null) await _closeDocument(path);
    if (_owners[path]?.request != request) throw const PdfMissing();
    if (uri) {
      descriptor = await storageAccessChannel.invokeMethod<String>('openPdf', path);
      if (descriptor == null || _owners[path]?.request != request) throw const PdfMissing();
    }
    return await _loadDocument(path, descriptor ?? path, password, portable, uri);
  } catch (_) {
    if (_owners[path]?.request == request) _owners.remove(path);
    if (descriptor != null) await storageAccessChannel.invokeMethod<void>('closePdf', descriptor);
    rethrow;
  }
}

Future<PdfContents> _loadDocument(String path, String file, String? password, bool portable, bool uri) =>
    PdfWorker.shared.run(() => _asked(() {
      if (portable && !PdfLinks.regularFile(file)) throw const PdfMissing();
      final before = FileStat.statSync(file);
      if (before.type != FileSystemEntityType.file) throw const PdfMissing();
      final RandomAccessFile source;
      try {
        source = File(file).openSync();
      } on FileSystemException {
        throw const PdfMissing();
      }
      PdfFileView? view;
      try {
        if (portable && !PdfLinks.regularFile(file)) throw const PdfMissing();
        final stamp = pdfHandleStamp(file, source);
        if (stamp.length != before.size || stamp.modified != before.modified || FileStat.statSync(file).changed != before.changed) {
          throw const PdfMissing();
        }
        view = PdfFileView(source, stamp.length, password);
        final document = view.document;
        final readOnly = !uri && File(file).statSync().mode & 0x92 == 0 || pdfium.FPDF_GetDocPermissions(document) & 32 == 0;
        final contents = (book: _bookOf(document), sizes: _sizesOf(document), readOnly: readOnly, stamp: stamp);
        _open[path] = _OpenDocument(file, source, view, password, stamp, portable);
        return contents;
      } catch (_) {
        view?.close();
        source.closeSync();
        rethrow;
      }
    }));

Future<void> closePdf(String path, {Object? owner}) {
  if (owner != null && _owners[path]?.owner != owner) return Future.value();
  _owners.remove(path);
  return _closeDocument(path);
}

Future<void> _closeDocument(String path) async {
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

Object? pdfSelectionRevision(String path) => _owners[path]?.revision;

void _invalidateSelection(String path) {
  final lease = _owners[path];
  if (lease != null) _owners[path] = (owner: lease.owner, request: lease.request, revision: Object());
}

Future<void> changePdf(String path, List<PdfChange> changes) {
  _invalidateSelection(path);
  return _applyPdfChanges(path, changes);
}

Future<void> _applyPdfChanges(String path, List<PdfChange> changes) => PdfWorker.shared.run(() {
  final open = _documentAt(path);
  open.pending = netChanges([...open.pending, ...changes]);
  if (changes.any((change) => change.mark.origin != null)) return open.refresh();
  for (final change in changes) {
    applyPdfChange(open.page(change.page), change);
  }
});

Future<PdfStamp> savePdf(String path, List<PdfChange> changes, {Object? owner}) async {
  final lease = _owners[path];
  if (lease == null || owner != null && lease.owner != owner) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
  _invalidateSelection(path);
  if (!path.startsWith('content://')) return _saveDocument(path, changes, null);
  final file = await storageAccessChannel.invokeMethod<String>('openPdf', path);
  if (file == null) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
  try {
    if (_owners[path]?.request != lease.request) throw const PdfSaveFailed(PdfSaveProblem.cannotOpen);
    return await _saveDocument(path, changes, file);
  } finally {
    await storageAccessChannel.invokeMethod<void>('closePdf', file);
  }
}

Future<PdfStamp> _saveDocument(String path, List<PdfChange> changes, String? file) => PdfWorker.shared.run(() {
  final open = _documentAt(path);
  open.checkFile();
  try {
    open.stamp = savePdfMarks(file ?? open.file, changes, expected: open.stamp, password: open.password, portable: open.portable);
  } on PdfSaveFailed catch (failure) {
    if (failure.restored case final stamp?) open.stamp = stamp;
    rethrow;
  }
  open.pending.removeRange(0, math.min(open.pending.length, changes.length));
  return open.stamp;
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

PdfPageText _textOf(pdf.FPDF_PAGE page, {bool geometry = true, int? excerptLimit}) => using((arena) {
  final text = pdfium.FPDFText_LoadPage(page);
  if (text == nullptr) return PdfPageText(Uint32List(0), Float32List(0));
  try {
    final frame = PdfFrame.of(page);
    final count = math.max(0, pdfium.FPDFText_CountChars(text));
    if (excerptLimit != null && count > excerptLimit) return PdfPageText(Uint32List(0), Float32List(0));
    final chars = Uint32List(count);
    final boxes = Float32List(geometry ? count * 4 : 0);
    final box = arena<pdf.FS_RECTF>();
    for (var i = 0; i < count; i++) {
      chars[i] = pdfium.FPDFText_GetUnicode(text, i);
      if (excerptLimit != null && chars[i] > 32 &&
          (pdfium.FPDFText_IsGenerated(text, i) != 0 || pdfium.FPDFText_HasUnicodeMapError(text, i) != 0)) {
        return PdfPageText(Uint32List(0), Float32List(0));
      }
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

Future<(int, int)> _startBook(String path, bool portable) => PdfWorker.shared.run(() {
  if (portable && !PdfLinks.regularFile(path)) throw FileSystemException('Missing file', path);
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

Stream<String> libraryPdfPages(String path, {bool portable = false}) async* {
  const batchSize = 16;
  var page = 0;
  int? total;
  while (total == null || page < total) {
    final (id, count) = await _startBook(path, portable);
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

Future<bool Function()?> preparePdfSelection(String path, PdfStamp expected, {required bool Function() wanted}) async {
  final revision = pdfSelectionRevision(path);
  bool current() => revision != null && pdfSelectionRevision(path) == revision && wanted();
  if (!current() || !await _matchesReader(path, expected, current) || !current()) return null;
  return () =>
      current() &&
      PdfLinks.regularFile(path) &&
      pdfStamp(path, maxLength: expected.length) == expected &&
      PdfLinks.regularFile(path);
}

Future<bool> _matchesReader(String path, PdfStamp expected, bool Function() wanted) => PdfWorker.shared.run(() {
  final open = _documentAt(path);
  return open.file == path && open.stamp == expected && open.pending.isEmpty &&
      PdfLinks.regularFile(path) && pdfStamp(path, maxLength: expected.length) == expected;
}, wanted: wanted);

final _unverifiedText = RegExp(
  r'/[^\x00\t\n\f\r ()<>\[\]/%]*#|'
  r'/(?:ToUnicode|Differences|ActualText|ObjStm|Filter|Encrypt|FontFile|Type0|Type3|CIDFont|ExtGState|OC|'
  r'SMask|CharProcs|FontDescriptor|Widths|Encoding(?![ \t\r\n]*/WinAnsiEncoding\b)|Symbol|ZapfDingbats)',
);

Future<PdfPageText?> plainPdfText(String path, int page, {bool Function()? wanted}) => PdfWorker.shared.run(() {
  final open = _documentAt(path);
  final length = open.stamp.length;
  if (open.file != path || open.pending.isNotEmpty || length <= 0 || length > 256 * 1024) return null;
  return using((arena) {
    final buffer = arena<Uint8>(length);
    final bytes = buffer.asTypedList(length);
    open.source.setPositionSync(0);
    if (open.source.readIntoSync(bytes) != length) return null;
    final digest = pdfDigest(arena);
    digest.add(bytes);
    if (digest.finish() != open.stamp.digest || _unverifiedText.hasMatch(String.fromCharCodes(bytes))) return null;
    final document = pdfium.FPDF_LoadMemDocument64(buffer.cast(), length, nullptr);
    if (document == nullptr) return null;
    try {
      final handle = loadPdfPage(document, page);
      try {
        return _plainPage(handle);
      } finally {
        pdfium.FPDF_ClosePage(handle);
      }
    } finally {
      pdfium.FPDF_CloseDocument(document);
    }
  });
}, wanted: wanted);

bool _standardFont(pdf.FPDF_PAGEOBJECT object, Pointer<Char> name) {
  final font = pdfium.FPDFTextObj_GetFont(object);
  if (font == nullptr || pdfium.FPDFFont_GetIsEmbedded(font) != 0) return false;
  final count = pdfium.FPDFFont_GetBaseFontName(font, name, 64);
  if (count < 2 || count > 64) return false;
  final family = String.fromCharCodes(name.cast<Uint8>().asTypedList(count - 1));
  return const {'Helvetica', 'Courier', 'Times-Roman'}.contains(family);
}

PdfPageText? _plainPage(pdf.FPDF_PAGE handle) {
  final count = pdfium.FPDFPage_CountObjects(handle);
  if (!PdfFrame.of(handle).upright || count < 1 || count > 2048 || pdfium.FPDFPage_GetAnnotCount(handle) != 0) return null;
  return using((arena) {
    final rgba = arena<UnsignedInt>(4);
    final matrix = arena<pdf.FS_MATRIX>();
    final name = arena<Char>(64);
    for (var i = 0; i < count; ++i) {
      final object = pdfium.FPDFPage_GetObject(handle, i);
      if (object == nullptr || pdfium.FPDFPageObj_GetType(object) != pdf.FPDF_PAGEOBJ_TEXT ||
          !_standardFont(object, name) ||
          pdfium.FPDFPageObj_GetMatrix(object, matrix) == 0 ||
          matrix.ref.a <= 0 || matrix.ref.d <= 0 || matrix.ref.b != 0 || matrix.ref.c != 0 ||
          pdfium.FPDFPageObj_CountMarks(object) != 0 ||
          pdfium.FPDFTextObj_GetTextRenderMode(object) != pdf.FPDF_TEXT_RENDERMODE.FPDF_TEXTRENDERMODE_FILL ||
          pdfium.FPDFPageObj_GetFillColor(object, rgba, rgba + 1, rgba + 2, rgba + 3) == 0 ||
          rgba[3] != 255 || rgba[0] > 64 || rgba[1] > 64 || rgba[2] > 64) {
        return null;
      }
      final clip = pdfium.FPDFPageObj_GetClipPath(object);
      if (clip != nullptr && pdfium.FPDFClipPath_CountPaths(clip) > 0) return null;
    }
    final text = _textOf(handle, excerptLimit: 16000);
    return text.turned || text.length == 0 ? null : text;
  });
}
