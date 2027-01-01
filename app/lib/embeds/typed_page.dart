import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../canvas/render/text_box.dart';
import '../canvas/render/typed_page_layout.dart';
import '../kit/scroll.dart';
import '../src/rust/api.dart' show TypedPageOut;
import '../theme/brand.dart';
import 'embed_pill.dart';
import 'pdf_search_bar.dart' show PdfHeaderButton;
import 'text_typing.dart';

class PageTools extends StatelessWidget {
  const PageTools({super.key, required this.id, required this.wide, required this.onToggleWide, this.onInsertPicture, this.markdown});

  final int id;
  final bool wide;
  final VoidCallback? onToggleWide;
  final VoidCallback? onInsertPicture;
  final Widget? markdown;

  @override
  Widget build(BuildContext context) => PillTools.of(context)?.extra == true ? const SizedBox.shrink() :
      Row(mainAxisSize: MainAxisSize.min, children: [
        ?markdown,
        if (onInsertPicture case final insert?)
          PdfHeaderButton(Icons.add_photo_alternate_outlined, 'Insert picture', insert, key: ValueKey('page-picture-$id'), width: 44),
        if (onToggleWide != null)
          PdfHeaderButton(wide ? Icons.close_fullscreen : Icons.open_in_full,
              wide ? 'Restore size' : 'Open wide', onToggleWide, width: 44),
      ]);
}

class TypedPageWindow extends StatefulWidget {
  const TypedPageWindow({
    super.key,
    required this.id,
    required this.page,
    required this.typing,
    this.showMarkdown = false,
    required this.onEdit,
    required this.onDone,
    required this.onFull,
    this.imageInfo,
    this.imageOf,
  });

  final int id;
  final TypedPageOut page;
  final TypedText? typing;
  final bool showMarkdown;
  final ValueChanged<Offset?> onEdit;
  final VoidCallback onDone;
  final VoidCallback onFull;
  final PageImageInfo Function(int assetId)? imageInfo;
  final ui.Image? Function(int assetId, double side)? imageOf;

  @override
  State<TypedPageWindow> createState() => TypedPageWindowState();
}

class TypedPageWindowState extends State<TypedPageWindow> {
  final _scroll = ScrollController();
  TextEditingValue? _lastValue;
  TypedPageLayout? _layout;
  (int, String, double, int, int, int, int, double?, double?)? _layoutKey;
  int _layoutBuilds = 0;

  @visibleForTesting
  int get debugLayoutBuilds => _layoutBuilds;

  void _clearLayout() {
    _layout?.dispose();
    _layout = null;
    _layoutKey = null;
  }

  TypedPageLayout _ensureLayout(
    TypedPageOut page,
    double width, {
    required Color ink,
    required Color paper,
    required Color sheetColor,
    required Color lineColor,
    required Color subtleInk,
  }) {
    final key = (
      page.stamp,
      page.text,
      width,
      ink.toARGB32(),
      paper.toARGB32(),
      sheetColor.toARGB32(),
      lineColor.toARGB32(),
      page.paperWidthMm,
      page.paperHeightMm,
    );
    final kept = _layout;
    if (kept != null && _layoutKey == key) return kept;
    final layout = kept ?? TypedPageLayout();
    layout.update(
      page.text,
      showMarkdown: widget.showMarkdown,
      width: width,
      ink: ink,
      paper: paper,
      sheetColor: sheetColor,
      lineColor: lineColor,
      subtleInk: subtleInk,
      paperWidthMm: page.paperWidthMm,
      paperHeightMm: page.paperHeightMm,
      imageInfo: widget.imageInfo,
    );
    _layout = layout;
    _layoutKey = key;
    _layoutBuilds++;
    return layout;
  }

  @override
  void initState() {
    super.initState();
    widget.typing?.typing.addListener(_onTypingChanged);
    if (widget.typing != null) _scrollToCaret(force: true);
  }

  @override
  void didUpdateWidget(TypedPageWindow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.typing != widget.typing) {
      oldWidget.typing?.typing.removeListener(_onTypingChanged);
      widget.typing?.typing.addListener(_onTypingChanged);
      _lastValue = null;
      if (widget.typing != null) _scrollToCaret(force: true);
    }
    if (widget.typing != null || widget.showMarkdown != oldWidget.showMarkdown) _clearLayout();
  }

  @override
  void dispose() {
    widget.typing?.typing.removeListener(_onTypingChanged);
    _clearLayout();
    _scroll.dispose();
    super.dispose();
  }

  void _onTypingChanged() {
    final typing = widget.typing;
    if (typing == null) return;
    final value = typing.typing.value;
    if (value == _lastValue) return;
    _lastValue = value;
    _scrollToCaret();
  }

  void _scrollToCaret({bool force = false}) {
    final typing = widget.typing;
    if (typing == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || (!force && !typing.focus.hasFocus)) return;
      final value = typing.typing.value;
      if (!value.selection.isValid) return;
      final field = typing.focus.context?.findAncestorStateOfType<EditableTextState>()?.renderEditable;
      final scrollBox = _scroll.position.context.storageContext.findRenderObject() as RenderBox?;
      if (field == null || scrollBox == null || !field.hasSize) return;
      final caret = MatrixUtils.transformRect(field.getTransformTo(scrollBox), field.getLocalRectForCaret(value.selection.extent));
      final top = _scroll.offset + caret.top - typedPagePadding.top;
      final bottom = _scroll.offset + caret.bottom + typedPagePadding.bottom - _scroll.position.viewportDimension;
      if (caret.top < 0) {
        _scroll.jumpTo(top.clamp(0.0, _scroll.position.maxScrollExtent));
      } else if (caret.bottom > _scroll.position.viewportDimension) {
        _scroll.jumpTo(bottom.clamp(0.0, _scroll.position.maxScrollExtent));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final paginated = widget.page.paperWidthMm != null && widget.page.paperHeightMm != null;
    final sheetColor = dark ? t.surface : (paginated ? t.sheetPlain : Colors.white);
    final trayColor = paginated ? t.desk : (dark ? t.desk : Colors.white);
    final typing = widget.typing;
    return Material(
      color: trayColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: LayoutBuilder(builder: (context, constraints) {
              final width = math.max(1.0, constraints.maxWidth);
              if (typing != null) {
                if (typing.storedWidth == null) typing.width = width;
                final style = textBoxStyle(t.ink, typedPageSize);
                final pad = typing.paginated
                    ? const EdgeInsets.symmetric(
                        horizontal: typedPageTrayInset + 40,
                        vertical: typedPageTrayInset + 36,
                      )
                    : typedPagePadding;
                return KitScroll(
                  controller: _scroll,
                  always: true,
                  child: SingleChildScrollView(
                    key: ValueKey('page-scroll-${widget.id}'),
                    controller: _scroll,
                    child: CustomPaint(
                      painter: typing.paginated
                          ? _SheetBackdrop(
                              sheetWidth: math.max(1.0, width - 2 * typedPageTrayInset),
                              paperWidthMm: typing.paperWidthMm!,
                              paperHeightMm: typing.paperHeightMm!,
                              sheetColor: sheetColor,
                              lineColor: t.line,
                            )
                          : null,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(minHeight: constraints.maxHeight, minWidth: width),
                        child: Padding(
                          padding: pad,
                          child: ListenableBuilder(
                            listenable: typing.typing,
                            builder: (context, _) => Stack(children: [
                              if (typing.typing.text.isEmpty)
                                ExcludeSemantics(
                                  child: Text(
                                    'Type here',
                                    maxLines: 1,
                                    softWrap: false,
                                    textScaler: TextScaler.noScaling,
                                    style: style.copyWith(color: t.ink.withValues(alpha: 0.45)),
                                  ),
                                ),
                              MarkdownField(
                                typed: typing,
                                style: style,
                                caret: 2.0,
                                caretColor: t.accent,
                                label: 'Page',
                                onDone: widget.onDone,
                                onFull: widget.onFull,
                                imageOf: widget.imageOf,
                              ),
                            ]),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }
              final layout = _ensureLayout(
                widget.page,
                width,
                ink: t.ink,
                paper: trayColor,
                sheetColor: sheetColor,
                lineColor: t.line,
                subtleInk: t.graphite,
              );
              final height = math.max(constraints.maxHeight, layout.box.height);
              return KitScroll(
                controller: _scroll,
                always: true,
                child: SingleChildScrollView(
                  key: ValueKey('page-scroll-${widget.id}'),
                  controller: _scroll,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (details) => widget.onEdit(details.localPosition),
                    child: Semantics(
                      label: 'Page, ${widget.page.text}',
                      child: CustomPaint(
                        size: Size(width, height),
                        painter: _PagePainter(layout, _scroll, widget.imageOf),
                      ),
                    ),
                  ),
                ),
              );
            }),
          ),
        ],
      ),
    );
  }
}

class _SheetBackdrop extends CustomPainter {
  const _SheetBackdrop({
    required this.sheetWidth,
    required this.paperWidthMm,
    required this.paperHeightMm,
    required this.sheetColor,
    required this.lineColor,
  });

  final double sheetWidth;
  final double paperWidthMm;
  final double paperHeightMm;
  final Color sheetColor;
  final Color lineColor;

  @override
  void paint(Canvas canvas, Size size) {
    final sheetHeight = math.max(120.0, sheetWidth * (paperHeightMm / paperWidthMm));
    final fill = Paint()..color = sheetColor;
    final edge = Paint()
      ..color = lineColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    var y = typedPageTrayInset;
    while (y < size.height) {
      final rect = Rect.fromLTWH(typedPageTrayInset, y, sheetWidth, sheetHeight);
      canvas.drawRect(rect, fill);
      canvas.drawRect(rect, edge);
      y += sheetHeight + typedPageSheetGap;
    }
  }

  @override
  bool shouldRepaint(_SheetBackdrop old) =>
      sheetWidth != old.sheetWidth ||
      paperWidthMm != old.paperWidthMm ||
      paperHeightMm != old.paperHeightMm ||
      sheetColor != old.sheetColor ||
      lineColor != old.lineColor;
}

class _PagePainter extends CustomPainter {
  _PagePainter(this.layout, this.scroll, this.imageOf) : super(repaint: scroll);

  final TypedPageLayout layout;
  final ScrollController scroll;
  final ui.Image? Function(int assetId, double side)? imageOf;

  @override
  void paint(Canvas canvas, Size size) {
    final seen = scroll.hasClients
        ? Rect.fromLTWH(0, scroll.offset, size.width, scroll.position.viewportDimension)
        : null;
    layout.paint(canvas, seen: seen, imageOf: imageOf);
  }

  @override
  bool shouldRepaint(_PagePainter old) => layout != old.layout || scroll != old.scroll || imageOf != old.imageOf;
}
