import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'open_pdf.dart';
import 'pdf_marking.dart';
import 'pdf_pages_view.dart';
import 'pdf_panel.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';
import 'pdf_segments.dart';

class PdfWindow extends StatelessWidget {
  const PdfWindow({super.key, required this.reading, required this.press, required this.cursor, required this.pen});

  final PdfReading reading;
  final PdfPress Function(PointerDownEvent event) press;
  final MouseCursor Function() cursor;
  final PdfPen Function() pen;

  static const _step = 60.0;
  static const _panelWidth = 250.0;
  static const _narrow = 480.0;

  Map<ShortcutActivator, VoidCallback> get _keys {
    void page(int by) => reading.scrollBy(0, by * 0.9 * (reading.scroll?.height ?? 0));
    int? edge(int? Function(List<int> pages) of) => switch (reading.scroll?.layout.pages) {
      final pages? => of(pages),
      null => null,
    };
    return {
      const SingleActivator(LogicalKeyboardKey.arrowUp): () => reading.scrollBy(0, -_step),
      const SingleActivator(LogicalKeyboardKey.arrowDown): () => reading.scrollBy(0, _step),
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () => reading.scrollBy(-_step, 0),
      const SingleActivator(LogicalKeyboardKey.arrowRight): () => reading.scrollBy(_step, 0),
      const SingleActivator(LogicalKeyboardKey.pageUp): () => page(-1),
      const SingleActivator(LogicalKeyboardKey.pageDown): () => page(1),
      const SingleActivator(LogicalKeyboardKey.space): () => page(1),
      const SingleActivator(LogicalKeyboardKey.home): () => reading.goTo(edge((pages) => pages.first) ?? reading.page),
      const SingleActivator(LogicalKeyboardKey.end): () => reading.goTo(edge((pages) => pages.last) ?? reading.page, down: 1),
      const SingleActivator(LogicalKeyboardKey.keyF, control: true): reading.find,
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true): reading.find,
    };
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.desk,
      child: LayoutBuilder(builder: (context, constraints) {
        final narrow = constraints.maxWidth < _narrow;
        return ListenableBuilder(
          listenable: Listenable.merge([reading.pdf, reading.chrome]),
          builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(
              height: 49,
              decoration: BoxDecoration(color: t.surface, border: Border(bottom: BorderSide(color: t.line))),
              child: switch (reading.finder) {
                final finder? => PdfSearchBar(finder: finder, narrow: narrow, onClose: reading.closeFinder),
                null => _header(),
              },
            ),
            Expanded(child: _body(t, narrow)),
          ]),
        );
      }),
    );
  }

  Widget _header() {
    final ready = reading.pdf.contents != null;
    return Row(children: [
      PdfHeaderButton(Icons.toc, reading.panelOpen ? 'Hide contents and marks' : 'Contents and marks',
          ready ? () => reading.panelOpen = !reading.panelOpen : null, selected: reading.panelOpen),
      Expanded(
        child: Align(alignment: AlignmentDirectional.centerStart, child: _PageButton(reading: reading)),
      ),
      PdfHeaderButton(Icons.search, 'Search', ready ? reading.find : null),
      Tooltip(
        message: 'Where marks are saved',
        child: PdfSegments(
          compact: true,
          values: const [false, true],
          selected: reading.marking.stay,
          name: (stay) => stay ? 'Canvelis' : 'PDF',
          onChanged: (stay) => reading.marking.stay = stay,
        ),
      ),
      const SizedBox(width: 8),
    ]);
  }

  Widget _body(BrandTokens t, bool narrow) {
    if (reading.pdf.trouble case final trouble?) return _Trouble(trouble);
    final pages = CallbackShortcuts(
      bindings: _keys,
      child: Focus(
        focusNode: reading.focus,
        child: Semantics(label: 'PDF pages', child: PdfPagesView(key: reading.viewKey, reading: reading, press: press, cursor: cursor, pen: pen)),
      ),
    );
    final open = reading.panelOpen && reading.scroll != null;
    return Stack(children: [
      PositionedDirectional(start: open && !narrow ? _panelWidth : 0, top: 0, end: 0, bottom: 0, child: pages),
      if (open)
        PositionedDirectional(
          start: 0,
          top: 0,
          end: narrow ? 0 : null,
          bottom: 0,
          width: narrow ? null : _panelWidth,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: t.surface,
              border: narrow ? null : BorderDirectional(end: BorderSide(color: t.line)),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: PdfPanel(reading: reading, onPicked: () {
                if (narrow) reading.panelOpen = false;
              }),
            ),
          ),
        ),
    ]);
  }
}

class _Trouble extends StatelessWidget {
  const _Trouble(this.trouble);

  final PdfTrouble trouble;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(
        switch (trouble) {
          PdfTrouble.missing => "Canvelis can't find this PDF.",
          PdfTrouble.locked => 'This PDF is locked with a password.',
          PdfTrouble.damaged => "Canvelis can't open this PDF. It may be damaged.",
        },
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 14, color: BrandTokens.of(context).ink),
      ),
    ),
  );
}

class _PageButton extends StatefulWidget {
  const _PageButton({required this.reading});

  final PdfReading reading;

  @override
  State<_PageButton> createState() => _PageButtonState();
}

class _PageButtonState extends State<_PageButton> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  bool _typing = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus && _typing) setState(() => _typing = false);
    });
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _type() {
    _text
      ..text = '${widget.reading.page + 1}'
      ..selection = TextSelection(baseOffset: 0, extentOffset: _text.text.length);
    setState(() => _typing = true);
    _focus.requestFocus();
  }

  void _go(String typed) {
    final pages = widget.reading.scroll?.layout.pages;
    final wanted = int.tryParse(typed);
    if (pages != null && wanted != null) {
      final page = pages.reduce((a, b) => (b - wanted + 1).abs() < (a - wanted + 1).abs() ? b : a);
      widget.reading.goTo(page);
    }
    setState(() => _typing = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final style = TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink);
    if (_typing) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text('Page ', style: style),
          SizedBox(
            width: 56,
            child: DefaultTextEditingShortcuts(
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.escape): () => setState(() => _typing = false),
                },
                child: TextField(
                  key: const ValueKey('pdf-page-field'),
                  controller: _text,
                  focusNode: _focus,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                  textAlign: TextAlign.center,
                  style: style,
                  decoration: const InputDecoration(isDense: true),
                  onSubmitted: _go,
                ),
              ),
            ),
          ),
        ]),
      );
    }
    return Tooltip(
      message: 'Go to page',
      excludeFromSemantics: true,
      child: ListenableBuilder(
        listenable: widget.reading,
        builder: (context, _) => TextButton(
          key: const ValueKey('pdf-page'),
          onPressed: _type,
          style: TextButton.styleFrom(
            foregroundColor: t.ink,
            textStyle: style,
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.symmetric(horizontal: 6),
          ),
          child: Text('Page ${widget.reading.page + 1}', maxLines: 1, overflow: TextOverflow.ellipsis,
              semanticsLabel: 'Page ${widget.reading.page + 1}. Go to page'),
        ),
      ),
    );
  }
}
