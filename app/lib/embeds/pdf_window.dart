import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'embed_bar.dart';
import 'embed_title.dart';
import 'pdf_marking.dart';
import 'pdf_pages_view.dart';
import 'pdf_panel.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';
import 'pdf_speaker.dart';
import 'pdf_tool_button.dart';
import 'pdf_trouble_view.dart';

class PdfWindow extends StatelessWidget {
  const PdfWindow({super.key, required this.reading, required this.title, required this.tool, required this.pages});

  final PdfReading reading;
  final EmbedTitle title;
  final PdfToolChoice tool;
  final PdfPagesArea pages;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    PdfBar(reading: reading, title: title, tool: tool),
    Expanded(child: pages),
  ]);
}

class PdfBar extends StatelessWidget {
  const PdfBar({super.key, required this.reading, required this.title, required this.tool, this.pinned});

  final PdfReading reading;
  final EmbedTitle title;
  final PdfToolChoice tool;
  final PinnedUse? pinned;

  @override
  Widget build(BuildContext context) => Material(
    child: LayoutBuilder(builder: (context, constraints) => ListenableBuilder(
      listenable: Listenable.merge([reading.pdf, reading.chrome]),
      builder: (context, _) {
        final narrow = constraints.maxWidth < _narrow;
        final ready = reading.pdf.contents != null;
        final width = pinned == null ? double.infinity : constraints.maxWidth;
        return EmbedBar(
          title: title,
          named: width >= 144,
          leading: width < 344 ? null : PdfHeaderButton(Icons.toc, reading.panelOpen ? 'Hide contents and marks' : 'Contents and marks',
              ready ? () => reading.panelOpen = !reading.panelOpen : null, selected: reading.panelOpen),
          pinned: pinned,
          children: [
            if (width >= 424) PdfPageButton(reading: reading, short: narrow),
            if (width >= 240) PdfHeaderButton(Icons.search, 'Search', ready ? reading.find : null),
            if (width >= 296) PdfToolButton(choice: tool),
            if (pinned?.grow case final grow? when width >= 192) PdfHeaderButton(Icons.unfold_more, 'Show full length', grow),
          ],
        );
      },
    )),
  );
}

class PdfPagesArea extends StatelessWidget {
  const PdfPagesArea({super.key, required this.reading, required this.press, required this.cursor, required this.pen, required this.onFind,
      required this.speaker, this.panelZoom = 1});

  final PdfReading reading;
  final PdfPress Function(PointerDownEvent event) press;
  final MouseCursor cursor;
  final PdfPen Function() pen;
  final VoidCallback onFind;
  final PdfSpeaker? speaker;
  final double panelZoom;

  static const _step = 60.0;
  static const _panelWidth = 250.0;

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
        final narrow = constraints.maxWidth * panelZoom < _narrow;
        return ListenableBuilder(
          listenable: Listenable.merge([reading.pdf, reading.chrome, speaker]),
          builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(child: _body(t, narrow, constraints.biggest * panelZoom)),
            if (speaker case final speaker? when speaker.speaksIn(reading)) PdfPlayer(speaker: speaker),
          ]),
        );
      }),
    );
  }

  Widget _body(BrandTokens t, bool narrow, Size shown) {
    if (reading.pdf.trouble != null) return PdfTroubleView(pdf: reading.pdf, onFind: onFind);
    final pages = CallbackShortcuts(
      bindings: _keys,
      child: Focus(
        focusNode: reading.focus,
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape && reading.marking.notePointer != null) {
            reading.marking.endNote(cancel: true);
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Semantics(label: 'PDF pages', child: PdfPagesView(key: reading.viewKey, reading: reading, press: press, cursor: cursor, pen: pen)),
      ),
    );
    final open = reading.panelOpen && reading.scroll != null && shown.width >= 200 && shown.height >= 96;
    return Stack(children: [
      PositionedDirectional(start: open && !narrow ? _panelWidth / panelZoom : 0, top: 0, end: 0, bottom: 0, child: pages),
      if (open)
        PositionedDirectional(
          start: 0,
          top: 0,
          end: narrow ? 0 : null,
          bottom: 0,
          width: narrow ? null : _panelWidth / panelZoom,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: t.surface,
              border: narrow ? null : BorderDirectional(end: BorderSide(color: t.line)),
            ),
            child: Material(
              type: MaterialType.transparency,
              child: LayoutBuilder(builder: (_, box) => FittedBox(
                child: SizedBox.fromSize(
                  size: box.biggest * panelZoom,
                  child: PdfPanel(reading: reading, onPicked: () {
                    if (narrow) reading.panelOpen = false;
                  }),
                ),
              )),
            ),
          ),
        ),
    ]);
  }
}

class PdfRestingBar extends StatelessWidget {
  const PdfRestingBar({super.key, required this.title, required this.page, required this.pinned, required this.reading,
      required this.drawn});

  final EmbedTitle title;
  final int page;
  final PinnedUse pinned;
  final PdfReading? Function() reading;
  final Future<void> Function() drawn;

  VoidCallback _inUse(void Function(PdfReading reading) act) => () async {
    pinned.start();
    await drawn();
    final opened = reading();
    await opened?.pdf.ready;
    if (opened != null && opened == reading()) act(opened);
  };

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, constraints) => EmbedBar(
    title: title,
    named: constraints.maxWidth >= 144,
    leading: constraints.maxWidth < 288 ? null : PdfHeaderButton(Icons.toc, 'Contents and marks', _inUse((reading) => reading.panelOpen = true)),
    pinned: pinned,
    children: [
      if (constraints.maxWidth >= 368) TextButton(
        onPressed: pinned.start,
        style: _pageStyle(BrandTokens.of(context)),
        child: Text(_pageLabel(page, short: constraints.maxWidth < _narrow),
            style: _pageText(BrandTokens.of(context)), maxLines: 1, semanticsLabel: 'Page ${page + 1}'),
      ),
      if (constraints.maxWidth >= 240) PdfHeaderButton(Icons.search, 'Search', _inUse((reading) => reading.find())),
      if (pinned.grow case final grow? when constraints.maxWidth >= 192) PdfHeaderButton(Icons.unfold_more, 'Show full length', grow),
    ],
  ));
}

const _narrow = 480.0;

String _pageLabel(int page, {required bool short}) => short ? '${page + 1}' : 'Page ${page + 1}';

TextStyle _pageText(BrandTokens t) => TextStyle(fontSize: 14, color: t.ink);

ButtonStyle _pageStyle(BrandTokens t) => TextButton.styleFrom(
  foregroundColor: t.ink,
  minimumSize: const Size(48, 48),
  padding: const EdgeInsets.symmetric(horizontal: 6),
);

class PdfPageButton extends StatefulWidget {
  const PdfPageButton({super.key, required this.reading, required this.short, this.side = false, this.total});

  final PdfReading reading;
  final bool short;
  final bool side;
  final int? total;

  @override
  State<PdfPageButton> createState() => _PdfPageButtonState();
}

class _PdfPageButtonState extends State<PdfPageButton> {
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
          if (!widget.short) Text('Page ', style: style),
          SizedBox(
            width: widget.side ? 36 : 56,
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
          child: _label(t, style),
        ),
      ),
    );
  }

  Widget _label(BrandTokens t, TextStyle style) {
    final page = widget.reading.page + 1;
    final total = widget.total;
    if (total == null) {
      return Text(_pageLabel(page - 1, short: widget.short), style: style, maxLines: 1, semanticsLabel: 'Page $page. Go to page');
    }
    return Semantics(
      label: 'Page $page of $total. Go to page',
      excludeSemantics: true,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: widget.side
            ? Column(mainAxisSize: MainAxisSize.min, children: [
                Text('$page', style: style.copyWith(fontWeight: FontWeight.bold)),
                DecoratedBox(
                  decoration: BoxDecoration(border: Border(top: BorderSide(color: t.line))),
                  child: Text('$total', style: TextStyle(fontSize: 11, color: t.graphite)),
                ),
              ])
            : Text(widget.short ? '$page / $total' : 'Page $page of $total', style: style),
      ),
    );
  }
}
