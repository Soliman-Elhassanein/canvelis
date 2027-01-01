import 'dart:async';

import 'package:flutter/material.dart';

import '../canvas/app/pdf_marks.dart';
import '../kit/buttons.dart';
import '../theme/brand.dart';
import 'pdf_reading.dart';

class PdfMarksList extends StatefulWidget {
  const PdfMarksList({super.key, required this.reading, required this.onPicked});

  final PdfReading reading;
  final VoidCallback onPicked;

  @override
  State<PdfMarksList> createState() => _PdfMarksListState();
}

class _PdfMarksListState extends State<PdfMarksList> {
  static const _pagesAtOnce = 20;

  bool _reading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_readAll());
  }

  Future<void> _readAll() async {
    final pages = widget.reading.scroll!.layout.pages;
    for (var at = 0; at < pages.length && mounted; at += _pagesAtOnce) {
      await widget.reading.pdf.wantMarks(pages.skip(at).take(_pagesAtOnce).toList(), patient: true);
    }
    if (mounted) setState(() => _reading = false);
  }

  static (String title, String kind) _wordsFor(PdfMark mark) => switch (mark) {
    PdfTextMark(:final words, :final kind) => ('“$words”', switch (kind) {
      PdfTextMarkKind.highlight => 'Highlight',
      PdfTextMarkKind.underline => 'Underline',
      PdfTextMarkKind.strikeOut => 'Strikethrough',
    }),
    PdfNoteMark(:final text) => (text, 'Note'),
    PdfInkMark(:final highlighter) => (highlighter ? 'Highlighter' : 'Pen', 'Drawing'),
  };

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.reading, widget.reading.pdf]),
    builder: (context, _) {
      final t = BrandTokens.of(context);
      final marks = widget.reading.marking.allMarks();
      if (marks.isEmpty) {
        return Padding(
          padding: const EdgeInsets.all(16),
          child: Align(
            alignment: AlignmentDirectional.topStart,
            child: Text(_reading ? 'Looking for marks…' : 'No marks yet.', style: TextStyle(fontSize: 14, color: t.graphite)),
          ),
        );
      }
      return ListView.builder(
        key: const ValueKey('pdf-marks'),
        itemCount: marks.length,
        itemBuilder: (context, index) => _row(marks[index], t),
      );
    },
  );

  Widget _row(({int page, PdfMark mark, bool inCanvas}) row, BrandTokens t) {
    final (title, kind) = _wordsFor(row.mark);
    return KitPress(
      press: () {
        widget.reading.reveal(row.page, [row.mark.boundsOn(widget.reading.pdf.contents!.sizes[row.page])]);
        widget.onPicked();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(border: Border(top: BorderSide(color: t.line))),
        child: IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: Color(row.mark.color).withValues(alpha: 1),
                borderRadius: BorderRadius.circular(2),
              ),
              child: const SizedBox(width: 4),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, maxLines: 3, overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13.5, height: 1.4, color: t.ink)),
                if (row.mark case PdfTextMark(:final comment) when comment.isNotEmpty)
                  Text(comment, style: TextStyle(fontSize: 14, height: 1.4, color: t.ink)),
                Text('$kind · page ${row.page + 1}${row.inCanvas ? ' · Canvelis' : ''}',
                    style: TextStyle(fontSize: 12, color: t.graphite)),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}
