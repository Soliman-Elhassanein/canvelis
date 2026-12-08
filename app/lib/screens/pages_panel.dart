import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../src/rust/api.dart' as core;
import 'cover_painter.dart';
import 'paper_painter.dart';
import '../theme/brand.dart';

/// Opens the Pages navigation and editing sheet/dialog for a paged canvas.
Future<void> showPagesPanel({
  required BuildContext context,
  required double viewportWidth,
  required String canvasTitle,
  required Map<int, ui.Image> assetImages,
  required VoidCallback onMutated,
  VoidCallback? onOpenCanvasOptions,
}) {
  Widget body(BuildContext sheetContext) => _PagesPanelBody(
    canvasTitle: canvasTitle,
    assetImages: assetImages,
    onMutated: onMutated,
    onOpenCanvasOptions: onOpenCanvasOptions,
    onClose: () => Navigator.of(sheetContext).pop(),
  );

  if (viewportWidth < 600) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.88),
      backgroundColor: BrandTokens.of(context).surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: body,
    );
  }

  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      backgroundColor: BrandTokens.of(dialogContext).surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 680),
        child: body(dialogContext),
      ),
    ),
  );
}

enum _PageMenuAction { addAfter, duplicate, moveUp, moveDown, delete }

class _PagesPanelBody extends StatefulWidget {
  const _PagesPanelBody({
    required this.canvasTitle,
    required this.assetImages,
    required this.onMutated,
    required this.onClose,
    this.onOpenCanvasOptions,
  });

  final String canvasTitle;
  final Map<int, ui.Image> assetImages;
  final VoidCallback onMutated;
  final VoidCallback onClose;
  final VoidCallback? onOpenCanvasOptions;

  @override
  State<_PagesPanelBody> createState() => _PagesPanelBodyState();
}

class _PagesPanelBodyState extends State<_PagesPanelBody> {
  late core.CanvasSpaceInfo _info;
  late List<core.PageSummaryOut> _pages;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    _info = core.canvasSpaceInfo();
    _pages = core.listPages();
  }

  void _jump(int index, {int fitMode = 1, bool closeAfter = false}) {
    if (index < 0 || index >= _pages.length) return;
    core.jumpToPage(index: index, fitMode: fitMode);
    _reload();
    setState(() => _statusMessage = null);
    widget.onMutated();
    if (closeAfter) {
      widget.onClose();
    }
  }

  void _addPage({required bool afterActive}) {
    final inserted = core.addPage(afterActive: afterActive);
    core.jumpToPage(index: inserted, fitMode: 1);
    setState(() {
      _statusMessage = null;
      _reload();
    });
    widget.onMutated();
  }

  void _handlePageAction(int index, _PageMenuAction action) {
    switch (action) {
      case _PageMenuAction.addAfter:
        core.jumpToPage(index: index, fitMode: 0);
        final inserted = core.addPage(afterActive: true);
        core.jumpToPage(index: inserted, fitMode: 1);
      case _PageMenuAction.duplicate:
        if (core.duplicatePage(index: index)) {
          core.jumpToPage(index: math.min(index + 1, core.listPages().length - 1), fitMode: 1);
        }
      case _PageMenuAction.moveUp:
        if (index > 0 && core.movePage(fromIndex: index, toIndex: index - 1)) {
          core.jumpToPage(index: index - 1, fitMode: 0);
        }
      case _PageMenuAction.moveDown:
        if (index + 1 < _pages.length && core.movePage(fromIndex: index, toIndex: index + 1)) {
          core.jumpToPage(index: index + 1, fitMode: 0);
        }
      case _PageMenuAction.delete:
        final err = core.deletePage(index: index);
        if (err != null) {
          setState(() => _statusMessage = err);
          return;
        }
    }
    setState(() {
      _statusMessage = null;
      _reload();
    });
    widget.onMutated();
  }

  @override
  Widget build(BuildContext context) {
    final active = _pages.isEmpty ? 0 : _info.activePageIndex.clamp(0, _pages.length - 1);
    final count = _pages.length;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Pages ($count)',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: BrandTokens.of(context).ink,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                style: IconButton.styleFrom(
                  visualDensity: VisualDensity.standard,
                  minimumSize: const Size(48, 48),
                ),
                icon: Icon(Icons.close, color: BrandTokens.of(context).ink, semanticLabel: 'Close pages'),
                onPressed: widget.onClose,
              ),
            ],
          ),
        ),
        Divider(height: 1, color: BrandTokens.of(context).line),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Column(
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: 'Previous page',
                    style: IconButton.styleFrom(
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(48, 48),
                    ),
                    icon: const Icon(Icons.chevron_left, semanticLabel: 'Previous page'),
                    onPressed: active > 0 ? () => _jump(active - 1, fitMode: 1) : null,
                  ),
                  Expanded(
                    child: Text(
                      count == 0 ? 'No pages' : 'Page ${active + 1} of $count',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: BrandTokens.of(context).ink,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Next page',
                    style: IconButton.styleFrom(
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(48, 48),
                    ),
                    icon: const Icon(Icons.chevron_right, semanticLabel: 'Next page'),
                    onPressed: active + 1 < count ? () => _jump(active + 1, fitMode: 1) : null,
                  ),
                ],
              ),
              if (count > 1)
                Slider(
                  key: const ValueKey('pages-scrub-slider'),
                  value: active.toDouble(),
                  min: 0,
                  max: (count - 1).toDouble(),
                  divisions: count - 1,
                  activeColor: BrandTokens.of(context).ink,
                  label: 'Page ${active + 1}',
                  onChanged: (value) => _jump(value.round(), fitMode: 1),
                ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('pages-fit-page-button'),
                      onPressed: count > 0 ? () => _jump(active, fitMode: 1, closeAfter: true) : null,
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.standard,
                        minimumSize: const Size(0, 48),
                        foregroundColor: BrandTokens.of(context).ink,
                        side: BorderSide(color: BrandTokens.of(context).line),
                      ),
                      icon: const Icon(Icons.fit_screen_outlined, size: 18),
                      label: const Text('Fit page'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('pages-fit-width-button'),
                      onPressed: count > 0 ? () => _jump(active, fitMode: 2, closeAfter: true) : null,
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.standard,
                        minimumSize: const Size(0, 48),
                        foregroundColor: BrandTokens.of(context).ink,
                        side: BorderSide(color: BrandTokens.of(context).line),
                      ),
                      icon: const Icon(Icons.swap_horiz, size: 18),
                      label: const Text('Fit width'),
                    ),
                  ),
                ],
              ),
              if (_statusMessage != null) ...[
                const SizedBox(height: 6),
                Text(
                  _statusMessage!,
                  style: TextStyle(fontSize: 13, color: BrandTokens.of(context).danger),
                ),
              ],
            ],
          ),
        ),
        Divider(height: 1, color: BrandTokens.of(context).line),
        Flexible(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            shrinkWrap: true,
            children: [
              if (_info.cover.hasCover) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: BrandTokens.of(context).desk,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: BrandTokens.of(context).line),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 40,
                        height: 54,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(5),
                          border: Border.all(color: BrandTokens.of(context).line),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: CoverPreviewCard(
                          cover: _info.cover,
                          title: widget.canvasTitle,
                          coverImage: _info.cover.imageAssetId != null
                              ? widget.assetImages[_info.cover.imageAssetId!]
                              : null,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Cover',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: BrandTokens.of(context).ink,
                              ),
                            ),
                            Text(
                              _info.cover.showTitle ? 'Shows canvas title' : 'Cover sheet',
                              style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
                            ),
                          ],
                        ),
                      ),
                      if (widget.onOpenCanvasOptions != null)
                        TextButton(
                          onPressed: () {
                            widget.onClose();
                            widget.onOpenCanvasOptions!();
                          },
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.standard,
                            minimumSize: const Size(56, 48),
                          ),
                          child: const Text('Edit'),
                        ),
                    ],
                  ),
                ),
              ],
              for (var i = 0; i < _pages.length; i++) ...[
                _PageRowTile(
                  key: ValueKey('page-item-$i'),
                  page: _pages[i],
                  active: i == active,
                  canMoveUp: i > 0,
                  canMoveDown: i + 1 < _pages.length,
                  canDelete: _pages.length > 1,
                  backgroundImage: _pages[i].paper.imageAssetId != null
                      ? widget.assetImages[_pages[i].paper.imageAssetId!]
                      : null,
                  onTap: () => _jump(i, fitMode: 1, closeAfter: true),
                  onAction: (action) => _handlePageAction(i, action),
                ),
                const SizedBox(height: 6),
              ],
              if (_pages.length <= 1)
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                  child: Text(
                    'A Pages canvas keeps at least 1 page.',
                    style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
                  ),
                ),
            ],
          ),
        ),
        Divider(height: 1, color: BrandTokens.of(context).line),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  key: const ValueKey('pages-add-after-button'),
                  onPressed: () => _addPage(afterActive: true),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.standard,
                    backgroundColor: BrandTokens.of(context).ink,
                    minimumSize: const Size(0, 48),
                  ),
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('Add after'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  key: const ValueKey('pages-add-end-button'),
                  onPressed: () => _addPage(afterActive: false),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.standard,
                    minimumSize: const Size(0, 48),
                    foregroundColor: BrandTokens.of(context).ink,
                    side: BorderSide(color: BrandTokens.of(context).line),
                  ),
                  icon: const Icon(Icons.playlist_add, size: 18),
                  label: const Text('Add at end'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _PageRowTile extends StatelessWidget {
  const _PageRowTile({
    super.key,
    required this.page,
    required this.active,
    required this.canMoveUp,
    required this.canMoveDown,
    required this.canDelete,
    required this.onTap,
    required this.onAction,
    this.backgroundImage,
  });

  final core.PageSummaryOut page;
  final bool active;
  final bool canMoveUp;
  final bool canMoveDown;
  final bool canDelete;
  final VoidCallback onTap;
  final ValueChanged<_PageMenuAction> onAction;
  final ui.Image? backgroundImage;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: active ? BrandTokens.of(context).desk : BrandTokens.of(context).surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: active ? BrandTokens.of(context).ink : BrandTokens.of(context).line,
          width: active ? 1.5 : 1.0,
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: InkWell(
              onTap: onTap,
              borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 64),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                  child: Row(
                    children: [
                      Container(
                        width: 38,
                        height: 50,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(5),
                          border: Border.all(color: BrandTokens.of(context).line),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: PaperPreviewCard(
                          spec: page.paper,
                          pageWidthMm: page.widthMm,
                          pageHeightMm: page.heightMm,
                          backgroundImage: backgroundImage,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Page ${page.pageNumber}',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: active ? BrandTokens.of(context).ink : BrandTokens.of(context).ink,
                              ),
                            ),
                            Text(
                              paperPatternLabel(page.paper.pattern),
                              style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          PopupMenuButton<_PageMenuAction>(
            key: ValueKey('page-menu-${page.pageNumber - 1}'),
            tooltip: 'Page ${page.pageNumber} actions',
            color: BrandTokens.of(context).surface,
            surfaceTintColor: Colors.transparent,
            style: IconButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(48, 48),
            ),
            icon: Icon(Icons.more_vert, color: BrandTokens.of(context).graphite),
            onSelected: onAction,
            itemBuilder: (_) => [
              const PopupMenuItem(value: _PageMenuAction.addAfter, child: Text('Add page after')),
              const PopupMenuItem(value: _PageMenuAction.duplicate, child: Text('Duplicate')),
              PopupMenuItem(
                value: _PageMenuAction.moveUp,
                enabled: canMoveUp,
                child: const Text('Move up'),
              ),
              PopupMenuItem(
                value: _PageMenuAction.moveDown,
                enabled: canMoveDown,
                child: const Text('Move down'),
              ),
              const PopupMenuDivider(),
              PopupMenuItem(
                value: _PageMenuAction.delete,
                enabled: canDelete,
                child: Text(
                  canDelete ? 'Delete' : 'Delete (keep at least 1 page)',
                  style: TextStyle(color: canDelete ? BrandTokens.of(context).danger : BrandTokens.of(context).graphite),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Circular `+` progress indicator shown when pulling below the final page.
class PullToAddPageIndicator extends StatelessWidget {
  const PullToAddPageIndicator({
    super.key,
    required this.overscrollPx,
    this.reducedMotion = false,
  });

  /// Fixed overscroll pull distance needed to commit a new page.
  static const double triggerThresholdPx = 96.0;

  final double overscrollPx;
  final bool reducedMotion;

  @override
  Widget build(BuildContext context) {
    final progress = (overscrollPx / triggerThresholdPx).clamp(0.0, 1.0);
    if (progress <= 0.02) {
      return const SizedBox.shrink();
    }
    final ready = progress >= 1.0;

    return IgnorePointer(
      child: Semantics(
        key: const ValueKey('pull-to-add-indicator'),
        liveRegion: true,
        label: ready ? 'Release to add page' : 'Pull to add page',
        excludeSemantics: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 48,
              height: 48,
              child: CustomPaint(
                painter: _PullProgressPainter(
                  tokens: BrandTokens.of(context),
                  progress: reducedMotion && ready ? 1.0 : progress,
                  ready: ready,
                ),
                child: Center(
                  child: Icon(
                    Icons.add,
                    size: 24,
                    color: ready ? BrandTokens.of(context).onInk : BrandTokens.of(context).ink,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: ready ? BrandTokens.of(context).ink : BrandTokens.of(context).surface.withValues(alpha: 0.92),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: ready ? BrandTokens.of(context).ink : BrandTokens.of(context).line,
                ),
              ),
              child: Text(
                ready ? 'Release to add page' : 'Pull further to add page',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: ready ? BrandTokens.of(context).onInk : BrandTokens.of(context).ink,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PullProgressPainter extends CustomPainter {
  const _PullProgressPainter({required this.progress, required this.ready, required this.tokens});

  final double progress;
  final bool ready;
  final BrandTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = (math.min(size.width, size.height) - 4) / 2;

    canvas.drawCircle(
      center,
      radius,
      Paint()..color = ready ? tokens.ink : tokens.surface.withValues(alpha: 0.96),
    );
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..color = ready ? tokens.ink : tokens.line
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.0,
    );
    if (!ready && progress > 0) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        -math.pi / 2,
        2 * math.pi * progress,
        false,
        Paint()
          ..color = tokens.ink
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 3.2,
      );
    }
  }

  @override
  bool shouldRepaint(_PullProgressPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.ready != ready || oldDelegate.tokens != tokens;
}
