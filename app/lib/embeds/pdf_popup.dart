import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/pdf_marks.dart';
import '../theme/brand.dart';
import 'pdf_marking.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';
import 'pdf_speaker.dart';

class PdfPopup extends StatelessWidget {
  const PdfPopup({super.key, required this.reading, required this.windowRect, required this.copyLabel, required this.onCopy,
      required this.highlight, required this.speaker, required this.keepsNote});

  final PdfReading reading;
  final Rect? Function() windowRect;
  final String copyLabel;
  final VoidCallback onCopy;
  final int Function() highlight;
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
          child: note != null ? _NoteCard(key: ObjectKey(note), note: note, onDone: reading.marking.closeNote, keepsNote: keepsNote) : _buttons(),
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

  Widget _buttons() {
    VoidCallback mark(PdfTextMarkKind kind) => () => reading.marking.markText(kind, highlight: highlight());
    return Row(mainAxisSize: MainAxisSize.min, children: [
      PdfHeaderButton(Icons.content_copy, copyLabel, onCopy),
      PdfHeaderButton(Icons.border_color, 'Highlight', mark(PdfTextMarkKind.highlight)),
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

  @override
  void dispose() {
    _text.dispose();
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
                    autofocus: !widget.note.readOnly,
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
