import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../canvas/adapters/pdf_reader_web.dart'
    if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/pdf_pages.dart' show PdfPages;
import '../canvas/app/pdf_text.dart' show PdfPart;
import '../canvas_folder.dart';
import '../embeds/pdf_import.dart' show pdfWindowRect;
import '../embeds/pdf_windows.dart';
import '../export/pdf_writer.dart' show PdfImage, writeImagePdf;
import '../library_paths.dart';
import '../pdf_links.dart';
import '../src/rust/api.dart' show EmbedListItem;
import 'extension_host.dart';

/// Host request handlers backing the PDF snippet demo package.
///
/// Request kinds:
/// * `pdf.region_to_pdf`: render a normalized page box to a one-page PDF copy.
/// * `canvas.add_pdf`: add a copied PDF from the canvas PDFs folder as an embed.
/// * `canvas.reveal_pdf`: open/focus a source PDF embed at a page/region.
///
/// Handlers return JSON-encodable maps on success and throw
/// [HostRequestError] on failure, which [ExtensionHost] resolves as
/// `ok = false` with `{"error": message}`.
class PdfRequests {
  PdfRequests({
    required this.engine,
    required this.controller,
    required this.windows,
    required this.canvasRoot,
    required this.area,
    required this.viewport,
    required this.phone,
    required this.alive,
    required this.embedItem,
    required this.revealEmbed,
    required this.framesChanged,
  });

  final RustEngine engine;
  final CanvasController controller;
  final PdfWindows windows;
  final String? Function() canvasRoot;
  final Rect Function() area;
  final Size Function() viewport;
  final bool Function() phone;
  final bool Function() alive;
  final EmbedListItem? Function(int id) embedItem;
  final void Function(EmbedListItem item) revealEmbed;
  final VoidCallback framesChanged;

  static const regionKind = 'pdf.region_to_pdf';
  static const addKind = 'canvas.add_pdf';
  static const revealKind = 'canvas.reveal_pdf';

  /// Registers all PDF request handlers under [owner].
  void register(Object owner) {
    final host = ExtensionHost.instance;
    host.registerRequestHandler(regionKind, regionToPdf, owner: owner);
    host.registerRequestHandler(addKind, addPdf, owner: owner);
    host.registerRequestHandler(revealKind, revealPdf, owner: owner);
  }

  /// Removes the PDF request handlers registered under [owner].
  void unregister(Object owner) {
    final host = ExtensionHost.instance;
    host.unregisterRequestHandler(regionKind, owner);
    host.unregisterRequestHandler(addKind, owner);
    host.unregisterRequestHandler(revealKind, owner);
  }

  /// Renders a region of a source PDF page into a new one-page PDF file.
  ///
  /// Payload: `{embed_id, page, box, dpi?, stem?}`.
  /// `box` is in the same normalized `0..1` displayed-page coordinates used
  /// by selection rects (`PdfPart`, top-left origin, rotation baked in), and
  /// may be `[x0, y0, x1, y1]` or `{x0, y0, x1, y1}`.
  /// Result: `{file_name}` where `file_name` is a copy name in the canvas PDFs
  /// folder suitable for `canvas.add_pdf`.
  Future<Object?> regionToPdf(Map<String, dynamic> payload) async {
    if (!alive()) throw const HostRequestError('The canvas closed');
    final embedId = _requireInt(payload['embed_id'], 'embed_id');
    final page = _requireInt(payload['page'], 'page');
    if (page < 0) throw const HostRequestError('page must be zero or greater');
    final box = _requireBox(payload['box']);
    var dpi = 200;
    final rawDpi = payload['dpi'];
    if (rawDpi != null) {
      if (rawDpi is! num || !rawDpi.isFinite) {
        throw const HostRequestError('dpi must be a number');
      }
      dpi = rawDpi.clamp(36, 600).round().toInt();
    }
    final stem = payload['stem'] is String ? payload['stem'] as String : null;
    final root = canvasRoot();
    if (root == null || root.isEmpty) {
      throw const HostRequestError('No canvas folder is open');
    }
    final folder = CanvasFolder.pdfFolder(root);
    final result = await windows.withSource(embedId, (path, sizes) async {
      if (!alive()) throw const HostRequestError('The canvas closed');
      if (page >= sizes.length) {
        throw HostRequestError('page $page is outside this PDF');
      }
      final size = sizes[page];
      if (!size.width.isFinite ||
          !size.height.isFinite ||
          size.width <= 0 ||
          size.height <= 0) {
        throw const HostRequestError('PDF page has no size');
      }
      // Selection boxes (PdfPart) are normalized 0..1 on the displayed page
      // (top-left origin, page rotation already baked in by PdfFrame). Render
      // the whole page at the requested DPI and crop the scaled rectangle.
      final scale = dpi / 72.0;
      final fullWidth = size.width * scale;
      final fullHeight = size.height * scale;
      if (!fullWidth.isFinite ||
          !fullHeight.isFinite ||
          fullWidth > 200000 ||
          fullHeight > 200000) {
        throw const HostRequestError('PDF page is too large to render');
      }
      final pagePixelsW = math.max(1, fullWidth.round());
      final pagePixelsH = math.max(1, fullHeight.round());
      final left = (box.left * pagePixelsW)
          .floor()
          .clamp(0, pagePixelsW - 1)
          .toInt();
      final top = (box.top * pagePixelsH)
          .floor()
          .clamp(0, pagePixelsH - 1)
          .toInt();
      final right = (box.right * pagePixelsW)
          .ceil()
          .clamp(left + 1, pagePixelsW)
          .toInt();
      final bottom = (box.bottom * pagePixelsH)
          .ceil()
          .clamp(top + 1, pagePixelsH)
          .toInt();
      final width = right - left;
      final height = bottom - top;
      if (width > 50000000 ~/ height) {
        throw const HostRequestError('Selected region is too large to render');
      }
      final pixels = await renderPdf(path, (
        page: page,
        pageWidth: pagePixelsW,
        pageHeight: pagePixelsH,
        left: left,
        top: top,
        width: width,
        height: height,
      ));
      if (!alive()) throw const HostRequestError('The canvas closed');
      final need = width * height * 4;
      if (pixels.length < need) {
        throw const HostRequestError('PDF render returned too few pixels');
      }
      // renderPdf returns BGRA with an opaque white background. PdfImage
      // wants RGBA, so swap blue and red and force alpha.
      final rgba = Uint8List(need);
      for (
        var source = 0, target = 0;
        source < need;
        source += 4, target += 4
      ) {
        rgba[target] = pixels[source + 2];
        rgba[target + 1] = pixels[source + 1];
        rgba[target + 2] = pixels[source];
        rgba[target + 3] = 255;
      }
      final pageWidthPt = math.max(1.0, (box.right - box.left) * size.width);
      final pageHeightPt = math.max(1.0, (box.bottom - box.top) * size.height);
      final bytes = writeImagePdf(
        PdfImage.opaque(rgba, width, height),
        width: pageWidthPt,
        height: pageHeightPt,
      );
      if (!alive()) throw const HostRequestError('The canvas closed');
      final fileName = await _writeUniquePdf(folder, stem, bytes);
      return <String, Object?>{'file_name': fileName};
    });
    if (result == null) {
      throw HostRequestError("Canvelis couldn't open PDF embed $embedId");
    }
    return result;
  }

  /// Adds a copied PDF from the canvas PDFs folder as a floating PDF embed.
  ///
  /// Payload: `{file_name, name?, pages?, at?}`.
  /// Result: `{embed_id}`.
  Future<Object?> addPdf(Map<String, dynamic> payload) async {
    if (!alive()) throw const HostRequestError('The canvas closed');
    final rawFile = payload['file_name'];
    if (rawFile is! String || rawFile.trim().isEmpty) {
      throw const HostRequestError('file_name is required');
    }
    final fileName = rawFile.trim();
    if (!PdfLinks.isCopyName(fileName)) {
      throw const HostRequestError('file_name must be a PDF copy name');
    }
    final root = canvasRoot();
    if (root == null || root.isEmpty) {
      throw const HostRequestError('No canvas folder is open');
    }
    final folder = CanvasFolder.pdfFolder(root);
    final path = LibraryPaths.context.join(folder, fileName);
    if (!PdfLinks.regularFile(path)) {
      throw HostRequestError('PDF file not found: $fileName');
    }
    final pages =
        _parsePages(payload['pages']) ?? const <PdfPages>[(first: 0, count: 1)];
    final rawName = payload['name'];
    final name = rawName is String && rawName.trim().isNotEmpty
        ? rawName.trim()
        : fileName.replaceFirst(RegExp(r'\.pdf$', caseSensitive: false), '');
    var bounds = area();
    if (bounds.width < 1 || bounds.height < 1) {
      final size = viewport();
      bounds =
          Offset.zero & Size(math.max(1, size.width), math.max(1, size.height));
    }
    var rect = pdfWindowRect(bounds, phone: phone());
    final at = _parsePoint(payload['at']);
    if (at != null) rect = rect.shift(at - rect.center);
    final id = controller.addPdf(
      name,
      link: fileName,
      original: false,
      pages: pages,
      rect: [rect.left, rect.top, rect.width, rect.height],
    );
    if (id == null) {
      throw const HostRequestError("Canvelis couldn't add that PDF");
    }
    framesChanged();
    return <String, Object?>{'embed_id': id};
  }

  /// Opens/focuses a PDF embed and jumps to a page (and optionally a box).
  ///
  /// Payload: `{embed_id, page?, box?}`. The box is in normalized `0..1` page
  /// coordinates, matching the selection payload. Returned page is the page
  /// index the source was revealed at.
  Future<Object?> revealPdf(Map<String, dynamic> payload) async {
    if (!alive()) throw const HostRequestError('The canvas closed');
    final id = _requireInt(payload['embed_id'], 'embed_id');
    final embed = engine.pdfEmbed(id);
    if (embed == null) throw HostRequestError('PDF embed $id not found');
    final page = payload['page'] == null
        ? embed.page
        : _requireInt(payload['page'], 'page');
    if (page < 0) throw const HostRequestError('page must be zero or greater');
    final rawBox = payload['box'];
    final box = rawBox == null ? null : _requireBox(rawBox);
    final item = embedItem(id);
    if (item != null) revealEmbed(item);
    final reading = windows.pinnedReading(id);
    try {
      await reading.pdf.ready;
    } catch (error) {
      throw HostRequestError("Canvelis couldn't open that PDF: $error");
    }
    if (!alive()) throw const HostRequestError('The canvas closed');
    final contents = reading.pdf.contents;
    if (contents == null) {
      throw const HostRequestError("Canvelis couldn't open that PDF");
    }
    if (page >= contents.book.pageCount) {
      throw HostRequestError('page $page is outside this PDF');
    }
    final shown = embed.pages.any(
      (part) => page >= part.$1 && page < part.$1 + part.$2,
    );
    if (!shown) {
      throw HostRequestError('page $page is not shown in this PDF embed');
    }
    reading.goTo(page);
    if (box != null) {
      final lines = <PdfPart>[box];
      if (reading.scroll?.layout.indexOf(page) != null) {
        reading.reveal(page, lines);
      } else {
        // The window/column may not have been laid out yet; retry briefly
        // after the next frames at the page level (box reveal is best-effort
        // until the reading has a scroll layout).
        void attempt(int remaining) {
          if (!alive()) return;
          final current = windows.readingOf(id);
          final layout = current?.scroll?.layout;
          if (current != null &&
              layout != null &&
              layout.indexOf(page) != null) {
            current.reveal(page, lines);
            return;
          }
          if (remaining <= 0) return;
          framesChanged();
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => attempt(remaining - 1),
          );
        }

        WidgetsBinding.instance.addPostFrameCallback((_) => attempt(2));
      }
    }
    return <String, Object?>{'ok': true, 'page': page};
  }

  static Future<String> _writeUniquePdf(
    String folder,
    String? stem,
    Uint8List bytes,
  ) async {
    final base = _safeStem(stem);
    try {
      final directory = Directory(folder);
      if (!directory.existsSync()) directory.createSync(recursive: true);
    } on FileSystemException catch (error) {
      throw HostRequestError(
        "Canvelis couldn't create the PDFs folder: ${error.message}",
      );
    }
    for (var number = 1; number < 100000; number++) {
      final fileName = number == 1 ? '$base.pdf' : '$base $number.pdf';
      final path = LibraryPaths.context.join(folder, fileName);
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      final file = File(path);
      try {
        file.createSync(exclusive: true);
      } on FileSystemException catch (error) {
        if (file.existsSync()) continue;
        throw HostRequestError(
          "Canvelis couldn't save the snippet PDF: ${error.message}",
        );
      }
      try {
        await file.writeAsBytes(bytes, flush: true);
      } catch (error) {
        try {
          file.deleteSync();
        } catch (_) {}
        throw HostRequestError(
          "Canvelis couldn't save the snippet PDF: $error",
        );
      }
      return fileName;
    }
    throw const HostRequestError(
      'Could not find a free name for the snippet PDF',
    );
  }

  static String _safeStem(String? raw) {
    var value = (raw ?? '').trim();
    value = value.replaceAll(RegExp(r'[\x00-\x1f\x7f<>:"/\\|?*]'), ' ');
    value = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (value.toLowerCase().endsWith('.pdf')) {
      value = value.substring(0, value.length - 4).trim();
    }
    value = value.replaceFirst(RegExp(r'^[.\s]+'), '').trim();
    if (value.length > 60) {
      var end = 60;
      final unit = value.codeUnitAt(end - 1);
      if (unit >= 0xD800 && unit <= 0xDBFF) end -= 1;
      value = value.substring(0, end).trim();
    }
    value = value.replaceAll(RegExp(r'[.\s]+$'), '');
    if (value.isEmpty || !PdfLinks.isCopyName('$value.pdf')) {
      return 'Snippet';
    }
    return value;
  }

  static PdfPart _requireBox(Object? raw) {
    final box = _parseBox(raw);
    if (box == null) {
      throw const HostRequestError(
        'box must be [x0, y0, x1, y1] or {x0, y0, x1, y1}',
      );
    }
    return box;
  }

  static PdfPart? _parseBox(Object? raw) {
    double? x0, y0, x1, y1;
    if (raw is List && raw.length >= 4) {
      x0 = _asDouble(raw[0]);
      y0 = _asDouble(raw[1]);
      x1 = _asDouble(raw[2]);
      y1 = _asDouble(raw[3]);
    } else if (raw is Map) {
      x0 = _asDouble(raw['x0'] ?? raw['left'] ?? raw[0]);
      y0 = _asDouble(raw['y0'] ?? raw['top'] ?? raw[1]);
      x1 = _asDouble(raw['x1'] ?? raw['right'] ?? raw[2]);
      y1 = _asDouble(raw['y1'] ?? raw['bottom'] ?? raw[3]);
    }
    if (x0 == null || y0 == null || x1 == null || y1 == null) return null;
    if (!x0.isFinite || !y0.isFinite || !x1.isFinite || !y1.isFinite) {
      return null;
    }
    if (x0 > x1) (x0, x1) = (x1, x0);
    if (y0 > y1) (y0, y1) = (y1, y0);
    x0 = x0.clamp(0.0, 1.0).toDouble();
    y0 = y0.clamp(0.0, 1.0).toDouble();
    x1 = x1.clamp(0.0, 1.0).toDouble();
    y1 = y1.clamp(0.0, 1.0).toDouble();
    if (x1 <= x0 || y1 <= y0) return null;
    return (left: x0, top: y0, right: x1, bottom: y1);
  }

  static List<PdfPages>? _parsePages(Object? raw) {
    if (raw == null) return null;
    if (raw is Map) {
      final first = _asInt(raw['first']);
      final count = _asInt(raw['count']);
      if (first == null || count == null || first < 0 || count < 1) {
        throw const HostRequestError(
          'pages must have first >= 0 and count >= 1',
        );
      }
      return [(first: first, count: count)];
    }
    if (raw is List) {
      final pages = <PdfPages>[];
      for (final item in raw) {
        if (item is! Map) {
          throw const HostRequestError('each page range must be an object');
        }
        final first = _asInt(item['first']);
        final count = _asInt(item['count']);
        if (first == null || count == null || first < 0 || count < 1) {
          throw const HostRequestError(
            'pages must have first >= 0 and count >= 1',
          );
        }
        pages.add((first: first, count: count));
      }
      if (pages.isEmpty) {
        throw const HostRequestError('pages must not be empty');
      }
      return pages;
    }
    throw const HostRequestError(
      'pages must be {first, count} or a list of them',
    );
  }

  static Offset? _parsePoint(Object? raw) {
    if (raw == null) return null;
    double? x, y;
    if (raw is List && raw.length >= 2) {
      x = _asDouble(raw[0]);
      y = _asDouble(raw[1]);
    } else if (raw is Map) {
      x = _asDouble(raw['x'] ?? raw[0]);
      y = _asDouble(raw['y'] ?? raw[1]);
    }
    if (x == null || y == null || !x.isFinite || !y.isFinite) {
      throw const HostRequestError('at must be [x, y] or {x, y}');
    }
    return Offset(x, y);
  }

  static int _requireInt(Object? raw, String name) {
    final value = _asInt(raw);
    if (value == null) throw HostRequestError('$name must be an integer');
    return value;
  }

  static int? _asInt(Object? raw) {
    const maxSafe = 9007199254740991;
    if (raw is int) return raw.abs() <= maxSafe ? raw : null;
    if (raw is num &&
        raw.isFinite &&
        raw.abs() <= maxSafe &&
        raw == raw.roundToDouble()) {
      return raw.toInt();
    }
    if (raw is String) {
      final parsed = int.tryParse(raw.trim());
      return parsed != null && parsed.abs() <= maxSafe ? parsed : null;
    }
    return null;
  }

  static double? _asDouble(Object? raw) {
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw.trim());
    return null;
  }
}
