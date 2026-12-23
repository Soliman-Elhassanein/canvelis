import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;

import '../canvas/app/pdf_pages.dart';
import '../theme/brand.dart';

typedef PdfChoice = ({bool original, List<PdfPages> pages});

Future<void> showPdfSheet({
  required BuildContext context,
  required String fileName,
  required int bytes,
  required PdfBook book,
  required bool mayEdit,
  required Future<void> Function(PdfChoice choice) onAdd,
}) {
  final phone = MediaQuery.sizeOf(context).width < 600;
  final sheet = PdfSheet(
    fileName: fileName,
    bytes: bytes,
    book: book,
    mayEdit: mayEdit,
    phone: phone,
    onAdd: onAdd,
  );
  if (phone) {
    return Navigator.of(context).push<void>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (context) => Scaffold(
        backgroundColor: BrandTokens.of(context).surface,
        body: SafeArea(
          child: CustomScrollView(slivers: [SliverFillRemaining(hasScrollBody: false, child: sheet)]),
        ),
      ),
    ));
  }
  return showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 430),
        child: SingleChildScrollView(child: sheet),
      ),
    ),
  );
}

enum _Show {
  whole('Whole PDF'),
  chapters('Chapters'),
  range('Page range');

  const _Show(this.label);

  final String label;
}

class PdfSheet extends StatefulWidget {
  const PdfSheet({
    super.key,
    required this.fileName,
    required this.bytes,
    required this.book,
    required this.mayEdit,
    required this.phone,
    required this.onAdd,
  });

  final String fileName;
  final int bytes;
  final PdfBook book;
  final bool mayEdit;
  final bool phone;
  final Future<void> Function(PdfChoice choice) onAdd;

  @override
  State<PdfSheet> createState() => _PdfSheetState();
}

class _PdfSheetState extends State<PdfSheet> {
  late final _chapters = pdfChapters(widget.book);
  late final _from = TextEditingController(text: '1');
  late final _to = TextEditingController(text: '$_pageCount');
  final _list = ScrollController();
  final _open = <PdfChapter>{};
  var _ticked = <PdfChapter>{};
  var _original = false;
  var _show = _Show.whole;
  var _adding = false;

  int get _pageCount => widget.book.pageCount;

  @override
  void dispose() {
    _from.dispose();
    _to.dispose();
    _list.dispose();
    super.dispose();
  }

  ({List<PdfPages> pages, String text}) get _chosen {
    switch (_show) {
      case _Show.whole:
        return (pages: [(first: 0, count: _pageCount)], text: pageCountText(_pageCount));
      case _Show.chapters:
        final picked = pickedChapters(_chapters, _ticked);
        if (picked.isEmpty) return (pages: const [], text: 'Pick at least one chapter');
        final pages = chapterPages(picked);
        final chapters = picked.length == 1 ? '1 chapter' : '${picked.length} chapters';
        return (pages: pages, text: '$chapters · ${pageCountText(countPages(pages))}');
      case _Show.range:
        final pages = typedPages(_from.text, _to.text, _pageCount);
        if (pages == null) return (pages: const [], text: 'Enter pages from 1 to $_pageCount');
        final span = pageSpan(pages.first, pages.first + pages.count - 1);
        return (pages: [pages], text: '${pageCountText(pages.count)} ($span)');
    }
  }

  Future<void> _add(List<PdfPages> pages) async {
    setState(() => _adding = true);
    await widget.onAdd((original: _original, pages: pages));
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final small = TextStyle(fontSize: 13, height: 1.4, color: t.graphite);
    final (:pages, :text) = _chosen;

    Widget label(String text) => Semantics(
      header: true,
      child: Text(text, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink)),
    );

    return PopScope(
      canPop: !_adding,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text('Add PDF', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: t.ink)),
                ),
              ),
              if (widget.phone)
                IconButton(
                  tooltip: 'Close',
                  onPressed: _adding ? null : () => Navigator.of(context).maybePop(),
                  icon: Icon(Icons.close, color: t.ink),
                ),
            ]),
            const SizedBox(height: 8),
            Row(children: [
              Icon(Icons.picture_as_pdf, size: 24, color: t.ink),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(
                    widget.fileName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.ink),
                  ),
                  Text('${pageCountText(_pageCount)} · ${_sizeText(widget.bytes)}', style: small),
                ]),
              ),
            ]),
            if (widget.mayEdit) ...[
              const SizedBox(height: 14),
              label('File'),
              const SizedBox(height: 6),
              _Segments<bool>(
                values: const [false, true],
                selected: _original,
                name: (original) => original ? 'Edit the original' : 'Make a copy',
                onChanged: _adding ? null : (bool original) => setState(() => _original = original),
              ),
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 37),
                child: Text(
                  _original
                      ? 'Your marks are saved into the file you picked.'
                      : 'The PDF is copied to your Canvelis folder. The file you picked never changes.',
                  style: small,
                ),
              ),
            ],
            const SizedBox(height: 10),
            label('Show'),
            const SizedBox(height: 6),
            _Segments<_Show>(
              values: [for (final show in _Show.values) if (show != _Show.chapters || _chapters.isNotEmpty) show],
              selected: _show,
              name: (show) => show.label,
              onChanged: _adding ? null : (_Show show) => setState(() => _show = show),
            ),
            const SizedBox(height: 10),
            switch (_show) {
              _Show.whole => Text(
                _pageCount == 1 ? 'The only page.' : 'All $_pageCount pages. You scroll them inside the window.',
                style: small,
              ),
              _Show.chapters => _chapterList(t),
              _Show.range => Row(children: [
                Expanded(child: _pageField(t, 'From', _from, valid: pages.isNotEmpty)),
                const SizedBox(width: 8),
                Expanded(child: _pageField(t, 'To', _to, valid: pages.isNotEmpty)),
              ]),
            },
            const SizedBox(height: 14),
            if (widget.phone) const Spacer(),
            Row(children: [
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(_adding && !_original ? 'Copying…' : text, style: small),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton(
                key: const ValueKey('pdf-add'),
                style: FilledButton.styleFrom(minimumSize: const Size(120, 48)),
                onPressed: _adding || pages.isEmpty ? null : () => _add(pages),
                child: const Text('Add'),
              ),
            ]),
          ],
        ),
      ),
    );
  }

  Widget _pageField(BrandTokens t, String label, TextEditingController controller, {required bool valid}) => Semantics(
    label: '$label page',
    child: Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: t.desk,
        border: Border.all(color: valid ? t.line : t.danger),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(children: [
        ExcludeSemantics(child: Text(label, style: TextStyle(fontSize: 13, color: t.graphite))),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            key: ValueKey('pdf-page-${label.toLowerCase()}'),
            controller: controller,
            enabled: !_adding,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15, color: t.ink),
            decoration: const InputDecoration(
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              disabledBorder: InputBorder.none,
              isDense: true,
              contentPadding: EdgeInsets.symmetric(vertical: 12),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
      ]),
    ),
  );

  Widget _chapterList(BrandTokens t) {
    final rows = <(PdfChapter, int)>[];
    void add(List<PdfChapter> chapters, int depth) {
      for (final chapter in chapters) {
        rows.add((chapter, depth));
        if (_open.contains(chapter)) add(chapter.parts, depth + 1);
      }
    }

    add(_chapters, 0);
    return Container(
      height: widget.phone ? 300 : 248,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(color: t.sheetPlain, borderRadius: BorderRadius.circular(10)),
      foregroundDecoration: BoxDecoration(
        border: Border.all(color: t.line),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Scrollbar(
          controller: _list,
          child: ListView.builder(
            key: const ValueKey('pdf-chapters'),
            controller: _list,
            itemCount: rows.length,
            itemBuilder: (context, index) => _chapterRow(t, rows[index].$1, rows[index].$2),
          ),
        ),
      ),
    );
  }

  Widget _chapterRow(BrandTokens t, PdfChapter chapter, int depth) {
    final ticked = chapterTicked(chapter, _ticked);
    final open = _open.contains(chapter);
    final span = pageSpan(chapter.first, chapter.last);
    void toggle() => setState(() => _ticked = toggleChapter(chapter, _ticked));
    return Row(children: [
      SizedBox(width: 12.0 * depth.clamp(0, 6)),
      if (chapter.parts.isEmpty)
        const SizedBox(width: 44)
      else
        IconButton(
          constraints: const BoxConstraints.tightFor(width: 44, height: 44),
          padding: EdgeInsets.zero,
          tooltip: '${open ? 'Hide' : 'Show'} parts of ${chapter.title}',
          onPressed: () => setState(() => open ? _open.remove(chapter) : _open.add(chapter)),
          icon: Icon(open ? Icons.expand_more : Icons.chevron_right, size: 24, color: t.ink),
        ),
      Expanded(
        child: Semantics(
          checked: ticked ?? false,
          mixed: ticked == null,
          label: '${chapter.title}, ${chapter.first == chapter.last ? 'page' : 'pages'} $span',
          onTap: _adding ? null : toggle,
          excludeSemantics: true,
          child: InkWell(
            onTap: _adding ? null : toggle,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Padding(
                padding: const EdgeInsetsDirectional.only(end: 12, top: 4, bottom: 4),
                child: Row(children: [
                  IgnorePointer(
                    child: SizedBox.square(
                      dimension: 20,
                      child: ExcludeFocus(
                        child: Checkbox(
                          tristate: true,
                          value: ticked,
                          onChanged: (_) {},
                          activeColor: t.ink,
                          checkColor: t.onInk,
                          side: BorderSide(width: 2, color: t.graphite),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      chapter.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14, color: t.ink),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(span, style: TextStyle(fontSize: 13, color: t.graphite)),
                ]),
              ),
            ),
          ),
        ),
      ),
    ]);
  }
}

String _sizeText(int bytes) {
  final mb = bytes / (1 << 20);
  if (mb >= 9.95) return '${mb.round()} MB';
  if (mb >= 0.95) return '${mb.toStringAsFixed(1)} MB';
  return '${(bytes / 1024).ceil()} KB';
}

class _Segments<T> extends StatelessWidget {
  const _Segments({required this.values, required this.selected, required this.name, required this.onChanged});

  final List<T> values;
  final T selected;
  final String Function(T value) name;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: t.desk,
        border: Border.all(color: t.line),
        borderRadius: BorderRadius.circular(10),
      ),
      child: IntrinsicHeight(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final value in values)
            Expanded(
              child: Semantics(
                button: true,
                inMutuallyExclusiveGroup: true,
                selected: value == selected,
                child: Material(
                  color: value == selected ? t.ink : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: switch (onChanged) { final change? => () => change(value), null => null },
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 42),
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        name(value),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: value == selected ? t.onInk : t.ink,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
  }
}
