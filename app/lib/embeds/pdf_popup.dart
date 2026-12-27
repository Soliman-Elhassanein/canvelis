import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/pdf_marks.dart';
import '../theme/brand.dart';
import 'pdf_comments.dart';
import 'pdf_reading.dart';
import 'pdf_row_menu.dart';
import 'pdf_search_bar.dart';
import 'pdf_speaker.dart';

Rect pdfPopupOnScreen(Rect part, Rect window, double readingWidth) {
  final zoom = window.width / readingWidth;
  return Rect.fromLTRB(part.left * zoom, part.top * zoom, part.right * zoom, part.bottom * zoom).shift(window.topLeft);
}

class PdfPopup extends StatelessWidget {
  const PdfPopup({super.key, required this.reading, required this.windowRect, this.bounds, required this.copyLabel, required this.onCopy,
      required this.highlight, required this.highlights, required this.onHighlight, required this.speaker, required this.keepsNote});

  final PdfReading reading;
  final Rect? Function() windowRect;
  final Rect? bounds;
  final String copyLabel;
  final VoidCallback onCopy;
  final int highlight;
  final List<(String, int)> highlights;
  final ValueChanged<int> onHighlight;
  final PdfSpeaker? speaker;
  final bool Function(PointerDownEvent press) keepsNote;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: reading,
    builder: (context, _) {
      if (reading.marking.dragging) return const SizedBox.shrink();
      final note = reading.marking.note;
      final edit = reading.marking.edit;
      final beside = switch ((note, edit)) {
        (_?, _) => reading.noteRect,
        (_, _?) => reading.editRect,
        _ => reading.picker.picking ? null : reading.pickedRect,
      };
      if (beside == null) return const SizedBox.shrink();
      final window = windowRect();
      if (window == null || reading.width <= 0) return const SizedBox.shrink();
      final screen = pdfPopupOnScreen(beside, window, reading.width);
      if (bounds != null && !screen.overlaps(bounds!)) return const SizedBox.shrink();
      return CustomSingleChildLayout(
        delegate: PdfPopupPlace(screen, pageTop: window.top, below: note != null || reading.marking.commenting),
        child: PopoverCard(
          key: const ValueKey('pdf-popup'),
          child: reading.marking.commenting
              ? PdfCommentCard(key: ObjectKey(edit), marking: reading.marking, keepsNote: keepsNote)
              : note != null
              ? _NoteCard(key: ObjectKey(note), note: note, remove: reading.marking.canRemoveNote ? reading.marking.removeNote : null,
                  onDone: reading.marking.closeNote, keepsNote: keepsNote)
              : _buttons(context, screen, edit),
        ),
      );
    },
  );

  void _say(void Function(PdfReading reading) say) {
    say(reading);
    reading.picker.clear();
  }

  Widget _buttons(BuildContext context, Rect text, PdfMark? edit) {
    final kind = edit is PdfTextMark ? edit.kind : null;
    final hasText = edit is! PdfInkMark;
    final current = edit is PdfInkMark || kind == PdfTextMarkKind.highlight ? edit!.color : highlight;
    VoidCallback mark(PdfTextMarkKind next, {int? color}) => () {
      if (edit == null) {
        if (color != null) onHighlight(color);
        reading.marking.markText(next, highlight: color ?? highlight);
      } else {
        reading.marking.changeMark(next, color ?? current);
      }
    };
    final buttons = reading.marking.commentReadOnly
        ? PdfHeaderButton.remove(context, reading.marking.replaceMark)
        : Wrap(children: [
      if (hasText) PdfHeaderButton(Icons.content_copy, copyLabel, onCopy),
      PdfRowMenu(
        beside: (overlay) => MatrixUtils.transformRect(context.findRenderObject()!.getTransformTo(overlay), text),
        button: (toggle, {required open}) => Row(mainAxisSize: MainAxisSize.min, children: [
          PdfHeaderButton.picture(
            Transform.translate(offset: Offset(highlights.isEmpty ? 0 : 6, 0), child: Stack(children: [
              const Icon(Icons.border_color),
              Positioned(left: 2, right: 2, bottom: 0, height: 4, child: ColoredBox(color: Color(current))),
            ])),
            'Highlight',
            mark(PdfTextMarkKind.highlight),
            selected: kind == PdfTextMarkKind.highlight,
          ),
          if (highlights.isNotEmpty) PdfHeaderButton.picture(
            Transform.translate(offset: const Offset(-12, 0), child: const Icon(Icons.arrow_drop_down)),
            'Highlight color', toggle, selected: open,
          ),
        ]),
        choices: (close) => [
          for (final (name, color) in highlights)
            TapRegion(
              groupId: reading,
              child: PdfHeaderButton.picture(ColorDot(color: Color(color), chosen: color == current), name, () {
                close();
                mark(PdfTextMarkKind.highlight, color: color)();
              }, selected: color == current),
            ),
        ],
      ),
      if (hasText) ...[
        PdfHeaderButton.picture(const Icon(Icons.format_underline), 'Underline',
            mark(PdfTextMarkKind.underline), selected: kind == PdfTextMarkKind.underline),
        PdfHeaderButton.picture(const Icon(Icons.format_strikethrough), 'Strikethrough',
            mark(PdfTextMarkKind.strikeOut), selected: kind == PdfTextMarkKind.strikeOut),
      ],
      if (edit is PdfTextMark && (kind == PdfTextMarkKind.highlight || edit.comment.isNotEmpty))
        TextButton.icon(
          onPressed: reading.marking.editComment,
          style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4)),
          icon: const Icon(Icons.add_comment_outlined, size: 20),
          label: Text(edit.comment.isEmpty ? 'Add note' : 'Edit note'),
        ),
      if (edit == null)
        PdfHeaderButton(Icons.add_comment, 'Add note', reading.marking.addNote)
      else
        PdfHeaderButton.remove(context, reading.marking.replaceMark),
      if (speaker case final speaker? when edit == null) ...[
        PdfHeaderButton(Icons.volume_up, 'Speak aloud', () => _say(speaker.speak)),
        PdfHeaderButton(Icons.play_circle_outline, 'Read from here', () => _say(speaker.readOn)),
      ],
    ]);
    if (edit == null) return buttons;
    final singleRow = MediaQuery.sizeOf(context).width >= 375 && MediaQuery.textScalerOf(context).scale(14) <= 14;
    return TapRegion(
      groupId: reading,
      onTapOutside: (_) => reading.marking.dismiss(),
      child: singleRow ? FittedBox(fit: BoxFit.scaleDown, child: buttons) : buttons,
    );
  }
}

class ColorDot extends StatelessWidget {
  const ColorDot({super.key, required this.color, required this.chosen});

  final Color? color;
  final bool chosen;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      width: 26,
      height: 26,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: t.edge),
        boxShadow: chosen ? [BoxShadow(color: t.ink, spreadRadius: 5), BoxShadow(color: t.surface, spreadRadius: 3)] : null,
      ),
      child: color == null ? const Icon(Icons.block, size: 22) : null,
    );
  }
}

class _NoteCard extends StatefulWidget {
  const _NoteCard({super.key, required this.note, required this.remove, required this.onDone, required this.keepsNote});

  final PdfNote note;
  final VoidCallback? remove;
  final ValueChanged<String> onDone;
  final bool Function(PointerDownEvent press) keepsNote;

  @override
  State<_NoteCard> createState() => _NoteCardState();
}

class _NoteCardState extends State<_NoteCard> {
  late final _text = TextEditingController(text: widget.note.typed);
  final _focus = FocusNode(debugLabel: 'PDF note');

  @override
  void initState() {
    super.initState();
    if (!widget.note.readOnly) _focus.requestFocus();
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _done() => widget.onDone(_text.text);

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return TapRegion(
      onTapOutside: (press) {
        if (!widget.keepsNote(press)) _done();
      },
      child: SizedBox(
        width: 290,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            DefaultTextEditingShortcuts(
              child: CallbackShortcuts(
                bindings: {const SingleActivator(LogicalKeyboardKey.escape): _done},
                child: SizedBox(
                  height: 84,
                  child: TextField(
                    key: const ValueKey('pdf-note'),
                    controller: _text,
                    onChanged: (text) => widget.note.typed = text,
                    focusNode: _focus,
                    readOnly: widget.note.readOnly,
                    expands: true,
                    maxLines: null,
                    maxLength: 10000,
                    keyboardType: TextInputType.multiline,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(fontSize: 14, color: t.ink),
                    decoration: const InputDecoration(hintText: 'Write a note', counterText: ''),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: Text(
                  widget.note.readOnly
                      ? 'Written in another app'
                      : widget.note.inCanvas ? 'Saved in this canvas' : 'Saved in the PDF',
                  style: TextStyle(fontSize: 13, color: t.graphite),
                ),
              ),
              if (widget.remove case final remove?) PdfHeaderButton.remove(context, remove),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(84, 44)),
                onPressed: _done,
                child: const Text('Done'),
              ),
            ]),
          ]),
        ),
      ),
    );
  }
}

class PdfPopupPlace extends SingleChildLayoutDelegate {
  const PdfPopupPlace(this.beside, {required this.pageTop, this.below = false});

  final Rect beside;
  final double pageTop;
  final bool below;

  static const _gap = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen().deflate(const EdgeInsets.all(_gap));

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    double fit(double at, double side, double room) => at.clamp(_gap, math.max(_gap, room - side - _gap));
    final above = beside.top - childSize.height - _gap;
    final under = beside.bottom + _gap;
    final fitsAbove = above >= math.max(_gap, pageTop);
    final fitsBelow = under + childSize.height + _gap <= size.height;
    return Offset(
      fit(beside.left - 20, childSize.width, size.width),
      fit(below ? (fitsBelow || !fitsAbove ? under : above) : (fitsAbove ? above : under), childSize.height, size.height),
    );
  }

  @override
  bool shouldRelayout(PdfPopupPlace old) => old.beside != beside || old.pageTop != pageTop || old.below != below;
}
