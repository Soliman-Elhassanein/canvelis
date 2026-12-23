import 'dart:async';
import 'dart:developer' show log;

import 'package:flutter/foundation.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/app/pdf_text.dart';
import 'pdf_rasters.dart';

enum PdfTrouble { missing, locked, damaged }

class PdfShelf {
  final _open = <String, OpenPdf>{};

  OpenPdf take(String path) => (_open[path] ??= OpenPdf._(path))
    .._users += 1
    .._idle?.cancel();

  void giveBack(OpenPdf pdf) {
    pdf._users -= 1;
    if (pdf._users > 0) return;
    pdf._idle = Timer(const Duration(seconds: 2), () => _close(pdf));
  }

  void _close(OpenPdf pdf) {
    if (_open[pdf.path] == pdf) _open.remove(pdf.path);
    pdf.dispose();
  }

  void dispose() => _open.values.toList().forEach(_close);
}

class OpenPdf extends ChangeNotifier {
  OpenPdf._(this.path) {
    ready = _read();
  }

  final String path;
  late final Future<void> ready;

  int _users = 0;
  Timer? _idle;
  bool _disposed = false;

  PdfContents? contents;
  PdfTrouble? trouble;
  PdfRasters? rasters;

  Future<void> _read() async {
    try {
      final read = await openPdf(path);
      if (_disposed) return;
      if (read.book.pageCount < 1) throw const FormatException('no pages');
      contents = read;
      rasters = PdfRasters((area, {wanted}) => renderPdf(path, area, wanted: wanted), read.sizes);
    } on PdfNeedsPassword {
      trouble = PdfTrouble.locked;
    } on PdfMissing {
      trouble = PdfTrouble.missing;
    } catch (error, stack) {
      log('Opening a PDF failed', error: error, stackTrace: stack);
      trouble = PdfTrouble.damaged;
    }
    if (!_disposed) notifyListeners();
  }

  Future<PdfPageText> text(int page) => readPdfText(path, page);

  @override
  void dispose() {
    _disposed = true;
    _idle?.cancel();
    rasters?.dispose();
    unawaited(closePdf(path));
    super.dispose();
  }
}
