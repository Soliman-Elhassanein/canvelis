import 'dart:async';
import 'dart:developer' show log;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../canvas/app/pdf_selection.dart';
import '../canvas/app/pdf_text.dart';

class PdfPicker {
  PdfPicker({required this.read, required this.changed, required this.picked});

  final Future<PdfPageText> Function(int index) read;
  final VoidCallback changed;
  final void Function(String text) picked;

  final _texts = <int, PdfPageText>{};
  final _asked = <int>{};
  PdfAt? _from;
  PdfAt? _to;
  bool _words = false;
  bool _picking = false;
  Object _run = Object();

  Map<int, PdfSpan> _spans = const {};
  Map<int, List<PdfPart>> _lines = const {};

  bool get picking => _picking;
  bool get isEmpty => _spans.isEmpty;
  Map<int, PdfSpan> get spans => _spans;
  Map<int, List<PdfPart>> get lines => _lines;

  String get text => _spans.keys.map(textOn).join('\n');

  ({int index, String text}) get textFromStart {
    final MapEntry(key: index, value: span) = _spans.entries.first;
    final text = _texts[index]!;
    return (index: index, text: text.textOf((first: span.first, count: text.length - span.first)));
  }

  String textOn(int index) => _texts[index]!.textOf(_spans[index]!);

  String wordsOn(int index) => textOn(index).replaceAll(RegExp(r'\s+'), ' ').trim();

  void begin(PdfAt at, {required bool words}) {
    _forget();
    _from = _to = at;
    _words = words;
    _picking = true;
    _update();
  }

  void extend(PdfAt at) {
    if (!_picking) return;
    _to = at;
    _update();
  }

  void finish() {
    _picking = false;
    changed();
    if (!isEmpty) picked(text);
  }

  void clear() {
    if (_from == null) return;
    _forget();
    _picking = false;
    changed();
  }

  void _forget() {
    _run = Object();
    _from = _to = null;
    _texts.clear();
    _asked.clear();
    _spans = const {};
    _lines = const {};
  }

  void _update() {
    final (from, to) = (_from!, _to!);
    for (final index in pdfPagesBetween(from, to)) {
      if (_asked.add(index)) unawaited(_load(index, _run));
    }
    if (pdfPagesBetween(from, to).any((index) => !_texts.containsKey(index))) return;
    _spans = pdfSelection(from, to, _texts, words: _words);
    _lines = {for (final MapEntry(key: index, value: span) in _spans.entries) index: _texts[index]!.linesOf(span)};
    changed();
    if (!_picking && !isEmpty) picked(text);
  }

  Future<bool> hasTextAt(PdfAt at) async => (await _read(at.index)).holdsTextAt(at.x, at.y);

  Future<PdfPageText> _read(int index) async {
    try {
      return await read(index);
    } catch (error, stack) {
      log('Reading the text of a PDF page failed', error: error, stackTrace: stack);
      return PdfPageText(Uint32List(0), Float32List(0));
    }
  }

  Future<void> _load(int index, Object run) async {
    final text = await _read(index);
    if (run != _run) return;
    _texts[index] = text;
    _update();
  }
}
