import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'embed_bar.dart';
import 'pdf_marking.dart';
import 'pdf_pages_view.dart';
import 'pdf_panel.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';
import 'pdf_segments.dart';
import 'pdf_speaker.dart';
import 'pdf_trouble_view.dart';

class PdfWindow extends StatelessWidget {
  const PdfWindow({super.key, required this.reading, required this.press, required this.cursor, required this.pen, required this.onFind,
      required this.speaker, this.name = '', this.pinned});

  final PdfReading reading;
  final PdfPress Function(PointerDownEvent event) press;
  final MouseCursor Function() cursor;
  final PdfPen Function() pen;
  final VoidCallback onFind;
  final PdfSpeaker? speaker;
  final String name;
  final PinnedUse? pinned;

  static const _step = 60.0;
  static const _panelWidth = 250.0;
  static const _narrow = 480.0;
  static const _roomForSegments = 400.0;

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
          listenable: Listenable.merge([reading.pdf, reading.chrome, speaker]),
          builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (pinned?.barShown ?? true)
              EmbedBar(name: name, pinned: pinned, children: switch (reading.finder) {
                final finder? => [Expanded(child: PdfSearchBar(finder: finder, narrow: narrow, onClose: reading.closeFinder))],
                null => _header(segments: pinned == null || constraints.maxWidth >= _roomForSegments),
              }),
            Expanded(child: _body(t, narrow)),
            if (speaker case final speaker? when speaker.speaksIn(reading)) PdfPlayer(speaker: speaker),
          ]),
        );
      }),
    );
  }

  List<Widget> _header({required bool segments}) {
    final ready = reading.pdf.contents != null;
    return [
      PdfHeaderButton(Icons.toc, reading.panelOpen ? 'Hide contents and marks' : 'Contents and marks',
          ready ? () => reading.panelOpen = !reading.panelOpen : null, selected: reading.panelOpen),
      Expanded(
        child: Align(alignment: AlignmentDirectional.centerStart, child: _PageButton(reading: reading)),
      ),
      PdfHeaderButton(Icons.search, 'Search', ready ? reading.find : null),
      if (segments) ...[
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
      ],
    ];
  }

  Widget _body(BrandTokens t, bool narrow) {
    if (reading.pdf.trouble != null) return PdfTroubleView(pdf: reading.pdf, onFind: onFind);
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

class PdfRestingBar extends StatelessWidget {
  const PdfRestingBar({super.key, required this.name, required this.page, required this.pinned, required this.reading});

  final String name;
  final int page;
  final PinnedUse pinned;
  final PdfReading? Function() reading;

  VoidCallback _inUse(void Function(PdfReading reading) act) => () async {
    await pinned.start();
    await WidgetsBinding.instance.endOfFrame;
    final opened = reading();
    await opened?.pdf.ready;
    if (opened != null && opened == reading()) act(opened);
  };

  @override
  Widget build(BuildContext context) => EmbedBar(name: name, pinned: pinned, children: [
    PdfHeaderButton(Icons.toc, 'Contents and marks', _inUse((reading) => reading.panelOpen = true)),
    Expanded(
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton(
          onPressed: pinned.start,
          style: _pageStyle(BrandTokens.of(context)),
          child: Text('Page ${page + 1}', maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ),
    ),
    PdfHeaderButton(Icons.search, 'Search', _inUse((reading) => reading.find())),
  ]);
}

TextStyle _pageText(BrandTokens t) => TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink);

ButtonStyle _pageStyle(BrandTokens t) => TextButton.styleFrom(
  foregroundColor: t.ink,
  textStyle: _pageText(t),
  minimumSize: const Size(48, 48),
  padding: const EdgeInsets.symmetric(horizontal: 6),
);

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
    final style = _pageText(t);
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
          style: _pageStyle(t),
          child: Text('Page ${widget.reading.page + 1}', maxLines: 1, overflow: TextOverflow.ellipsis,
              semanticsLabel: 'Page ${widget.reading.page + 1}. Go to page'),
        ),
      ),
    );
  }
}
