import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../theme/brand.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';

typedef PdfComment = ({PdfSpot spot, PdfTextMark mark, bool inCanvas});

Iterable<PdfComment> commentsOn(PdfReading reading) sync* {
  final scroll = reading.scroll;
  if (scroll == null) return;
  yield* pageComments(scroll, reading.pdf.marks, reading.marking.canvasMarksOn);
}

Iterable<PdfComment> pageComments(PdfScroll scroll, Map<int, List<PdfMark>> file, Iterable<PdfMark> Function(int) canvas) sync* {
  for (final spot in scroll.visible) {
    final page = scroll.layout.pages[spot.index];
    for (final inCanvas in [false, true]) {
      final marks = inCanvas ? canvas(page) : file[page] ?? const <PdfMark>[];
      for (final mark in marks.whereType<PdfTextMark>()) {
        if (mark.comment.isNotEmpty) yield (spot: spot, mark: mark, inCanvas: inCanvas);
      }
    }
  }
}

class PdfCommentPins extends StatelessWidget {
  const PdfCommentPins({super.key, required this.comments, required this.open, this.zoom = 1});

  final Iterable<PdfComment> comments;
  final ValueChanged<PdfComment> open;
  final double zoom;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final pins = <({PdfComment entry, Rect icon})>[];
    for (final entry in comments) {
      final spot = entry.spot;
      final line = entry.mark.lines.first;
      final height = (line.bottom - line.top) * spot.height;
      final side = (height / 2).clamp(spot.width * .005, spot.width * .04);
      final left = spot.left + spot.width * line.left;
      final top = spot.top + spot.height * line.top;
      pins.add((entry: entry, icon: Rect.fromLTWH(left - side / 2, top - side, side, side)));
    }
    void nearest(Offset at) {
      final pin = pins.reduce((a, b) => (at - a.icon.center).distanceSquared < (at - b.icon.center).distanceSquared ? a : b);
      open(pin.entry);
    }
    return Stack(children: [
      for (final pin in pins)
        Positioned.fromRect(
          rect: Rect.fromCenter(center: pin.icon.center, width: 44 / zoom, height: 44 / zoom),
          child: Tooltip(
            message: 'Read note',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (tap) => nearest(pin.icon.center + tap.localPosition - Offset(22, 22) / zoom),
              child: OverflowBox(
                minWidth: pin.icon.width, maxWidth: pin.icon.width,
                minHeight: pin.icon.height, maxHeight: pin.icon.height,
                child: FittedBox(child: Container(
                  key: const ValueKey('pdf-comment-icon'),
                  width: 23,
                  height: 23,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: t.penTip,
                      boxShadow: [BoxShadow(color: t.surface, spreadRadius: 1)]),
                  child: Icon(Icons.chat_outlined, color: swatchInk(t.penTip), size: 15),
                )),
              ),
            ),
          ),
        ),
    ]);
  }
}

class PdfCommentCard extends StatefulWidget {
  const PdfCommentCard({super.key, required this.marking, required this.keepsNote});

  final PdfMarking marking;
  final bool Function(PointerDownEvent press) keepsNote;

  @override
  State<PdfCommentCard> createState() => _PdfCommentCardState();
}

class _PdfCommentCardState extends State<PdfCommentCard> {
  late final _mark = widget.marking.edit as PdfTextMark;
  late final _text = TextEditingController(text: widget.marking.typedComment);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final marking = widget.marking;
    final readOnly = marking.commentReadOnly;
    return TapRegion(
      onTapOutside: (press) {
        if (!widget.keepsNote(press)) marking.keepNote();
      },
      child: SizedBox(
        width: 348,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
          child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
            Row(children: [
              const SizedBox(width: 6),
              Icon(Icons.chat_outlined, size: 19, color: t.ink),
              const SizedBox(width: 9),
              Expanded(child: Text(switch (_mark.kind) {
                PdfTextMarkKind.highlight => 'Highlight note',
                PdfTextMarkKind.underline => 'Underline note',
                PdfTextMarkKind.strikeOut => 'Strikethrough note',
              }, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: t.ink))),
              IconButton(tooltip: 'Close note', onPressed: marking.keepNote, icon: const Icon(Icons.close)),
            ]),
            DefaultTextEditingShortcuts(child: CallbackShortcuts(
              bindings: {const SingleActivator(LogicalKeyboardKey.escape): marking.keepNote},
              child: TextField(
                key: const ValueKey('pdf-comment'),
                controller: _text,
                onChanged: (text) => marking.typedComment = text,
                autofocus: !readOnly,
                readOnly: readOnly,
                minLines: 3,
                maxLines: 5,
                maxLength: readOnly ? null : 10000,
                keyboardType: TextInputType.multiline,
                style: TextStyle(fontSize: 17, height: 1.45, color: t.ink),
                decoration: const InputDecoration(hintText: 'Write a note…', counterText: '', filled: false,
                    contentPadding: EdgeInsets.symmetric(horizontal: 7, vertical: 5), border: InputBorder.none),
              ),
            )),
            Divider(color: t.line),
            Row(children: [
              if (readOnly)
                Expanded(child: Text('Read only', style: TextStyle(color: t.graphite)))
              else if (_mark.comment.isNotEmpty)
                TextButton.icon(onPressed: () => marking.closeNote(''), icon: const Icon(Icons.delete_outline),
                    label: const Text('Delete'), style: TextButton.styleFrom(foregroundColor: t.danger)),
              if (!readOnly) const Spacer(),
              if (marking.canRemoveComment) PdfHeaderButton.remove(context, marking.replaceMark),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(78, 44)),
                onPressed: marking.keepNote,
                child: const Text('Done'),
              ),
            ]),
          ])),
        ),
      ),
    );
  }
}
