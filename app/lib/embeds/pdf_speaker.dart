import 'dart:async';
import 'dart:developer' show log;

import 'package:flutter/material.dart';

import '../canvas/adapters/speech.dart';
import '../canvas/app/pdf_speech.dart';
import '../theme/brand.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';

class PdfSpeaker extends ChangeNotifier {
  PdfSpeaker({required this.refused});

  final VoidCallback refused;
  final _speech = Speech();

  PdfReading? _reading;
  final _ahead = <({int page, Future<String> Function() text})>[];
  List<String> _parts = const [];
  int _next = 0;
  int _page = 0;
  Object? _run;

  int get page => _page;
  bool get inColumn => _reading?.column == true;
  bool get paused => _run == null;
  bool speaksIn(PdfReading reading) => _reading == reading;

  void speak(PdfReading reading) => _start(reading, [
    for (final (:page, :text) in reading.pickedTexts) (page: page, text: () async => text),
  ]);

  void readOn(PdfReading reading) {
    final (:page, :text) = reading.textFromPicked;
    final pages = reading.scroll!.layout.pages;
    _start(reading, [
      (page: page, text: () async => text),
      for (final later in pages.skip(pages.indexOf(page) + 1)) (page: later, text: () => _textOn(reading, later)),
    ]);
  }

  static Future<String> _textOn(PdfReading reading, int page) async {
    try {
      final text = await reading.pdf.text(page);
      return text.textOf((first: 0, count: text.length));
    } catch (error, stack) {
      log('Reading a PDF page aloud failed', error: error, stackTrace: stack);
      return '';
    }
  }

  void _start(PdfReading reading, List<({int page, Future<String> Function() text})> texts) {
    stop();
    _reading = reading;
    reading.onColumnRest = _follow;
    _page = texts.first.page;
    _ahead.addAll(texts);
    resume();
  }

  void resume() {
    final run = _run = Object();
    notifyListeners();
    unawaited(_go(run));
  }

  void _follow() {
    final reading = _reading;
    if (paused || reading == null || !reading.column || _parts.isEmpty) return;
    final scroll = reading.scroll!;
    if (reading.columnView == null || !scroll.visible.any((spot) => scroll.layout.pages[spot.index] == page)) {
      reading.goTo(page);
    }
  }

  Future<void> _go(Object run) async {
    while (true) {
      while (_next < _parts.length) {
        final part = _parts[_next];
        final end = await _speech.say(part, language: speechLanguage(part));
        if (run != _run) return;
        if (end == SpeechEnd.refused) {
          stop();
          refused();
          return;
        }
        _next++;
      }
      if (_ahead.isEmpty) return stop();
      final (:page, :text) = _ahead.first;
      final parts = speechParts(await text());
      if (run != _run) return;
      _ahead.removeAt(0);
      _parts = parts;
      _next = 0;
      _page = page;
      _follow();
      notifyListeners();
    }
  }

  void pause() {
    _run = null;
    _speech.stop();
    notifyListeners();
  }

  void stop() {
    if (_reading == null) return;
    _reading!.onColumnRest = null;
    _reading = null;
    _ahead.clear();
    _parts = const [];
    _next = 0;
    pause();
  }

  void leave(PdfReading reading) {
    if (speaksIn(reading)) stop();
  }

  @override
  void dispose() {
    _reading?.onColumnRest = null;
    _run = null;
    _speech.dispose();
    super.dispose();
  }
}

class PdfPlayer extends StatelessWidget {
  const PdfPlayer({super.key, required this.speaker});

  final PdfSpeaker speaker;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      height: 49,
      padding: const EdgeInsets.symmetric(horizontal: 48),
      decoration: BoxDecoration(color: t.surface, border: Border(top: BorderSide(color: t.line))),
      child: Row(children: [
        speaker.paused
            ? PdfHeaderButton(Icons.play_arrow, 'Carry on reading', speaker.resume)
            : PdfHeaderButton(Icons.pause, 'Pause', speaker.pause),
        PdfHeaderButton(Icons.stop, 'Stop reading', speaker.stop),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            speaker.paused ? 'Paused on page ${speaker.page + 1}' : 'Reading page ${speaker.page + 1}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 14, color: t.ink),
          ),
        ),
      ]),
    );
  }
}
