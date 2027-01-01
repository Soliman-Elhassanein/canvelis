import 'package:flutter/material.dart';

import '../canvas/app/pdf_pages.dart';
import '../kit/buttons.dart';
import '../theme/brand.dart';
import 'pdf_marks_list.dart';
import 'pdf_reading.dart';
import 'pdf_segments.dart';

class PdfPanel extends StatelessWidget {
  const PdfPanel({super.key, required this.reading, required this.onPicked});

  final PdfReading reading;
  final VoidCallback onPicked;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: reading.chrome,
    builder: (context, _) => Column(children: [
      Padding(
        padding: const EdgeInsets.all(8),
        child: PdfSegments(
          values: const [false, true],
          selected: reading.panelMarks,
          name: (marks) => marks ? 'Marks' : 'Contents',
          onChanged: (marks) => reading.panelMarks = marks,
        ),
      ),
      Expanded(
        child: reading.panelMarks
            ? PdfMarksList(reading: reading, onPicked: onPicked)
            : _Contents(reading: reading, onPicked: onPicked),
      ),
    ]),
  );
}

class _Contents extends StatefulWidget {
  const _Contents({required this.reading, required this.onPicked});

  final PdfReading reading;
  final VoidCallback onPicked;

  @override
  State<_Contents> createState() => _ContentsState();
}

class _ContentsState extends State<_Contents> {
  double get _rowHeight => widget.reading.column ? 48 : 44;

  late final List<PdfContentsRow> _rows = contentsRows(
    pdfChapters(widget.reading.pdf.contents!.book),
    widget.reading.scroll!.layout.pages,
  );
  late final _list = ScrollController(
    initialScrollOffset: ((currentRow(_rows, widget.reading.page) ?? 0) - 3).clamp(0, _rows.length) * _rowHeight,
  );

  @override
  void dispose() {
    _list.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    if (_rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text('This PDF has no contents list.', style: TextStyle(fontSize: 14, color: t.graphite)),
      );
    }
    return ListenableBuilder(
      listenable: widget.reading,
      builder: (context, _) {
        final current = currentRow(_rows, widget.reading.page);
        return ListView.builder(
          key: const ValueKey('pdf-contents'),
          controller: _list,
          itemExtent: _rowHeight,
          itemCount: _rows.length,
          itemBuilder: (context, index) => _row(_rows[index], index == current, t),
        );
      },
    );
  }

  Widget _row(PdfContentsRow row, bool current, BrandTokens t) => Semantics(
    selected: current,
    child: Material(
      color: current ? t.selected : Colors.transparent,
      child: KitPress(
        press: () {
          widget.reading.goTo(row.page);
          widget.onPicked();
        },
        child: Padding(
          padding: EdgeInsetsDirectional.only(start: 12.0 + 12 * row.depth.clamp(0, 6), end: 12),
          child: Row(children: [
            Expanded(
              child: Tooltip(
                message: row.title,
                excludeFromSemantics: true,
                waitDuration: const Duration(milliseconds: 800),
                child: Text(
                  row.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, fontWeight: current || row.depth == 0 ? FontWeight.w600 : FontWeight.w400, color: t.ink),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text('${row.page + 1}', style: TextStyle(fontSize: 13, color: current ? t.markerText : t.graphite,
              fontWeight: current ? FontWeight.w700 : FontWeight.w400)),
          ]),
        ),
      ),
    ),
  );
}
