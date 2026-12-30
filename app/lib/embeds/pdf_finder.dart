import 'dart:async';
import 'dart:developer' show log;

import 'package:flutter/widgets.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/app/pdf_pages.dart';
import '../canvas/app/pdf_text.dart';

class PdfFinder extends ChangeNotifier {
  PdfFinder({required this.path, required this.pages, required this.startPage, required this.show});

  static Stream<String> libraryPages(String path, {required bool portable}) => libraryPdfPages(path, portable: portable);

  Future<void> locate(String query, int page) async {
    if (!pages.contains(page)) return;
    final run = ++_run;
    _pause?.cancel();
    _typed = query;
    field.text = query;
    current = null;
    matches.clear();
    searching = false;
    notifyListeners();
    try {
      final found = await searchPdf(path, query, [page], wanted: () => !_disposed && run == _run);
      if (_disposed || run != _run || found.isEmpty) return;
      matches.addAll(found);
      _go(0);
    } on PdfJobDropped {
      return;
    }
  }

  static const typingPause = Duration(milliseconds: 250);
  static const _pagesAtOnce = 20;

  final field = TextEditingController();
  final String path;
  final List<int> pages;
  final int Function() startPage;
  final void Function(PdfMatch match) show;

  final matches = <PdfMatch>[];
  int? current;
  bool searching = false;
  String _typed = '';
  Timer? _pause;
  int _run = 0;
  bool _disposed = false;

  bool get empty => _typed.trim().isEmpty;

  void type(String typed) {
    if (typed == _typed) return;
    _typed = typed;
    _run++;
    _pause?.cancel();
    matches.clear();
    current = null;
    searching = !empty;
    if (searching) _pause = Timer(typingPause, () => unawaited(_search(_run)));
    notifyListeners();
  }

  Future<void> _search(int run) async {
    final from = startPage();
    bool wanted() => !_disposed && run == _run;
    try {
      for (var at = 0; at < pages.length; at += _pagesAtOnce) {
        final some = pages.skip(at).take(_pagesAtOnce).toList();
        final found = await searchPdf(path, _typed, some, wanted: wanted);
        if (!wanted()) return;
        matches.addAll(found);
        if (current == null) {
          final next = matches.indexWhere((match) => match.page >= from);
          if (next >= 0) _go(next);
        }
        if (found.isNotEmpty) notifyListeners();
      }
      if (current == null && matches.isNotEmpty) _go(0);
    } on PdfJobDropped {
      return;
    } catch (error, stack) {
      log('Searching a PDF failed', error: error, stackTrace: stack);
    }
    if (!wanted()) return;
    searching = false;
    notifyListeners();
  }

  void _go(int index) {
    current = index;
    show(matches[index]);
    notifyListeners();
  }

  void step(int by) {
    final at = current;
    if (at != null) _go((at + by) % matches.length);
  }

  @override
  void dispose() {
    _disposed = true;
    field.dispose();
    _pause?.cancel();
    super.dispose();
  }
}
