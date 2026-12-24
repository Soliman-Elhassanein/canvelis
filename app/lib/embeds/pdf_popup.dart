import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/pdf_marks.dart';
import '../theme/brand.dart';
import 'pdf_marking.dart';
import 'pdf_reading.dart';
import 'pdf_row_menu.dart';
import 'pdf_search_bar.dart';
import 'pdf_speaker.dart';

class PdfPopup extends StatelessWidget {
  const PdfPopup({super.key, required this.reading, required this.windowRect, required this.copyLabel, required this.onCopy,
      required this.highlight, required this.highlights, required this.onHighlight, required this.speaker, required this.keepsNote});

  final PdfReading reading;
  final Rect? Function() windowRect;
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
      final window = windowRect();
      final note = reading.marking.note;
      final beside = note != null ? reading.noteRect : reading.picker.picking ? null : reading.pickedRect;
      if (window == null || beside == null) return const SizedBox.shrink();
      return CustomSingleChildLayout(
        delegate: PdfPopupPlace(_onScreen(beside, window), below: note != null),
        child: Material(
          key: const ValueKey('pdf-popup'),
          color: BrandTokens.of(context).surface,
          surfaceTintColor: Colors.transparent,
          elevation: 6,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: BrandTokens.of(context).line),
          ),
          child: note != null
              ? _NoteCard(key: ObjectKey(note), note: note, onDone: reading.marking.closeNote, keepsNote: keepsNote)
              : _buttons(context, _onScreen(beside, window)),
        ),
      );
    },
  );

  Rect _onScreen(Rect part, Rect window) {
    final zoom = window.width / reading.width;
    return Rect.fromLTRB(part.left * zoom, part.top * zoom, part.right * zoom, part.bottom * zoom).shift(window.topLeft);
  }

  void _say(void Function(PdfReading reading) say) {
    say(reading);
    reading.picker.clear();
  }

  Widget _buttons(BuildContext context, Rect text) {
    VoidCallback mark(PdfTextMarkKind kind, {int? color}) =>
        () => reading.marking.markText(kind, highlight: color ?? highlight);
    return Wrap(children: [
      PdfHeaderButton(Icons.content_copy, copyLabel, onCopy),
      PdfRowMenu(
        beside: (overlay) => MatrixUtils.transformRect(context.findRenderObject()!.getTransformTo(overlay), text),
        button: (toggle, {required open}) => Row(mainAxisSize: MainAxisSize.min, children: [
          PdfHeaderButton.picture(
            Stack(children: [
              const Icon(Icons.border_color),
              Positioned(left: 2, right: 2, bottom: 0, height: 4, child: ColoredBox(color: Color(highlight))),
            ]),
            'Highlight',
            mark(PdfTextMarkKind.highlight),
            width: 36,
          ),
          if (highlights.isNotEmpty) PdfHeaderButton(Icons.arrow_drop_down, 'Highlight color', toggle, width: 24, selected: open),
        ]),
        choices: (close) => [
          for (final (name, color) in highlights)
            PdfHeaderButton.picture(_ColorDot(color: Color(color), chosen: color == highlight), name, () {
              close();
              onHighlight(color);
              mark(PdfTextMarkKind.highlight, color: color)();
            }, selected: color == highlight),
        ],
      ),
      PdfHeaderButton(Icons.format_underline, 'Underline', mark(PdfTextMarkKind.underline)),
      PdfHeaderButton(Icons.format_strikethrough, 'Strikethrough', mark(PdfTextMarkKind.strikeOut)),
      PdfHeaderButton(Icons.add_comment, 'Add note', reading.marking.addNote),
      if (speaker case final speaker?) ...[
        PdfHeaderButton(Icons.volume_up, 'Speak aloud', () => _say(speaker.speak)),
        PdfHeaderButton(Icons.play_circle_outline, 'Read from here', () => _say(speaker.readOn)),
      ],
    ]);
  }
}

class _ColorDot extends StatelessWidget {
  const _ColorDot({required this.color, required this.chosen});

  final Color color;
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
        border: Border.all(color: t.line),
        boxShadow: chosen ? [BoxShadow(color: t.ink, spreadRadius: 5), BoxShadow(color: t.surface, spreadRadius: 3)] : null,
      ),
    );
  }
}

class _NoteCard extends StatefulWidget {
  const _NoteCard({super.key, required this.note, required this.onDone, required this.keepsNote});

  final PdfNote note;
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
  const PdfPopupPlace(this.beside, {this.below = false});

  final Rect beside;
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
    final fitsAbove = above >= _gap;
    final fitsBelow = under + childSize.height + _gap <= size.height;
    return Offset(
      fit(beside.left - 20, childSize.width, size.width),
      fit(below ? (fitsBelow || !fitsAbove ? under : above) : (fitsAbove ? above : under), childSize.height, size.height),
    );
  }

  @override
  bool shouldRelayout(PdfPopupPlace old) => old.beside != beside || old.below != below;
}
