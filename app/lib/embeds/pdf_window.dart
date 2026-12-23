import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'open_pdf.dart';
import 'pdf_pages_view.dart';
import 'pdf_reading.dart';

class PdfWindow extends StatelessWidget {
  const PdfWindow({super.key, required this.reading, required this.accepts});

  final PdfReading reading;
  final bool Function(PointerDownEvent event) accepts;

  static const _step = 60.0;

  Map<ShortcutActivator, VoidCallback> get _keys {
    void page(int by) => reading.scrollBy(0, by * 0.9 * (reading.scroll?.height ?? 0));
    final pages = reading.scroll?.layout.pages;
    return {
      const SingleActivator(LogicalKeyboardKey.arrowUp): () => reading.scrollBy(0, -_step),
      const SingleActivator(LogicalKeyboardKey.arrowDown): () => reading.scrollBy(0, _step),
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () => reading.scrollBy(-_step, 0),
      const SingleActivator(LogicalKeyboardKey.arrowRight): () => reading.scrollBy(_step, 0),
      const SingleActivator(LogicalKeyboardKey.pageUp): () => page(-1),
      const SingleActivator(LogicalKeyboardKey.pageDown): () => page(1),
      const SingleActivator(LogicalKeyboardKey.space): () => page(1),
      const SingleActivator(LogicalKeyboardKey.home): () => reading.goTo(pages?.first ?? 0),
      const SingleActivator(LogicalKeyboardKey.end): () => reading.goTo(pages?.last ?? 0, down: 1),
    };
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.desk,
      child: ListenableBuilder(
        listenable: reading.pdf,
        builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Container(
            height: 49,
            padding: const EdgeInsets.only(right: 8),
            decoration: BoxDecoration(color: t.surface, border: Border(bottom: BorderSide(color: t.line))),
            child: Row(children: [_PageButton(reading: reading)]),
          ),
          Expanded(child: switch (reading.pdf.trouble) {
            final trouble? => _Trouble(trouble),
            null => CallbackShortcuts(
              bindings: _keys,
              child: Focus(
                debugLabel: 'PDF pages',
                child: Semantics(label: 'PDF pages', child: PdfPagesView(reading: reading, accepts: accepts)),
              ),
            ),
          }),
        ]),
      ),
    );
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
          child: Text('Page ${widget.reading.page + 1}',
              semanticsLabel: 'Page ${widget.reading.page + 1}. Go to page'),
        ),
      ),
    );
  }
}
