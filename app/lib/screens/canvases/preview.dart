import 'dart:ui' show ClipOp;

import 'package:flutter/material.dart';

import '../../canvas_folder.dart';
import '../../previews.dart';
import '../../src/rust/api.dart' show PaperSpecOut, SpaceKind;
import '../../theme/brand.dart';

enum CanvasFileState {
  fine(canOpen: true, isError: false),
  corrupt(
    canOpen: false,
    isError: true,
    label: 'Corrupt',
    icon: Icons.broken_image_outlined,
  ),
  cantAccess(
    canOpen: false,
    isError: true,
    label: "Can't access",
    icon: Icons.lock_outline,
    dialogHeading: "Can't access canvas",
    dialogFallback: 'Canvelis does not have permission to read this file.',
  ),
  newerVersion(
    canOpen: false,
    isError: false,
    label: 'Newer version',
    icon: Icons.update,
    dialogHeading: 'Made with a newer version',
    dialogFallback: 'Update Canvelis before opening this canvas. Your file was not modified.',
  );

  const CanvasFileState({
    required this.canOpen,
    required this.isError,
    this.label,
    this.icon,
    this.dialogHeading = 'Corrupt canvas',
    this.dialogFallback = 'This .cnvl file could not be read. Your file was not modified.',
  });

  final bool canOpen;
  final bool isError;
  final String? label;
  final IconData? icon;
  final String dialogHeading;
  final String dialogFallback;

  static CanvasFileState of(FolderEntryKind kind, PreviewStatus? status) {
    if (kind == FolderEntryKind.corrupt || status == PreviewStatus.corrupt) return corrupt;
    if (kind == FolderEntryKind.cantAccess || status == PreviewStatus.cantAccess) return cantAccess;
    if (kind == FolderEntryKind.newerVersion || status == PreviewStatus.newerVersion) return newerVersion;
    return fine;
  }

  Color color(BrandTokens t) => isError ? t.danger : t.graphite;

  static String _formatModified(DateTime dt) {
    final local = dt.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  String subtitle(DateTime modified) => label ?? _formatModified(modified);

  String dialogMessage(String? reason) =>
      this == newerVersion ? dialogFallback : (reason ?? dialogFallback);

  bool showsBadge(PreviewResult? preview) =>
      canOpen && (preview?.status == PreviewStatus.ready || preview?.status == PreviewStatus.blank);
}

class _InfinitePaperPainter extends CustomPainter {
  const _InfinitePaperPainter(this.paper);

  final PaperSpecOut paper;

  bool get isTranslucent => paper.paperColor >> 24 != 0xFF;

  @override
  void paint(Canvas canvas, Size size) {
    if (isTranslucent) {
      final (width, height) = PreviewCache.sizeFor(PreviewCache.infiniteAspect);
      final source = Size(width.toDouble(), height.toDouble());
      final fitted = applyBoxFit(BoxFit.contain, source, size);
      final image = Alignment.center.inscribe(fitted.destination, Offset.zero & size);
      canvas
        ..save()
        ..clipRect(image, clipOp: ClipOp.difference, doAntiAlias: false);
    }
    PreviewCache.paintPaper(canvas, size, paper);
    if (isTranslucent) canvas.restore();
  }

  @override
  bool shouldRepaint(_InfinitePaperPainter oldDelegate) => paper != oldDelegate.paper;
}

Widget previewImage(PreviewResult preview, {int? cacheWidth}) {
  final paper = preview.infinitePaper;
  final painter = paper == null ? null : _InfinitePaperPainter(paper);
  return CustomPaint(
    painter: painter,
    child: Image.memory(
      preview.pngBytes!,
      fit: BoxFit.contain,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      cacheWidth: painter?.isTranslucent == true ? null : cacheWidth,
    ),
  );
}

class CanvasPreviewTile extends StatelessWidget {
  const CanvasPreviewTile({super.key, required this.kind, required this.preview});

  final FolderEntryKind kind;
  final PreviewResult? preview;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final state = CanvasFileState.of(kind, preview?.status);
    final Color bg;
    final Widget child;
    if (state.icon case final icon?) {
      bg = t.desk;
      child = Icon(icon, size: 22, color: state.color(t));
    } else if (preview?.status == PreviewStatus.ready && preview?.pngBytes != null) {
      bg = Colors.white;
      child = SizedBox.expand(child: previewImage(preview!));
    } else {
      bg = Colors.white;
      child = const SizedBox.shrink();
    }

    return Container(
      width: 50,
      height: 64,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: t.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(child: child),
          if (state.showsBadge(preview))
            Positioned(
              right: 2,
              bottom: 2,
              child: SpaceBadge(preview: preview!, compact: true),
            ),
        ],
      ),
    );
  }
}

class SpaceBadge extends StatelessWidget {
  const SpaceBadge({super.key, required this.preview, this.compact = false});

  final PreviewResult preview;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final pages = preview.spaceKind == SpaceKind.pages;
    final semanticLabel = pages ? '${preview.pageCount} pages' : 'Infinite space';
    return Container(
      key: ValueKey(pages ? 'tile-page-badge' : 'tile-infinite-badge'),
      padding: compact
          ? const EdgeInsets.symmetric(horizontal: 4, vertical: 1)
          : const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: t.surface.withValues(alpha: compact ? 0.9 : 0.92),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: t.line, width: 0.75),
      ),
      child: pages
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.description_outlined,
                  size: compact ? 9 : 11,
                  color: t.ink,
                  semanticLabel: semanticLabel,
                ),
                SizedBox(width: compact ? 2 : 3),
                Text(
                  '${preview.pageCount}',
                  style: TextStyle(
                    fontSize: compact ? 9.5 : 10.5,
                    fontWeight: FontWeight.w700,
                    color: t.ink,
                    height: compact ? 1.1 : null,
                  ),
                ),
              ],
            )
          : compact
              ? Text(
                  '∞',
                  semanticsLabel: semanticLabel,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: t.ink,
                    height: 1.0,
                  ),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.all_inclusive,
                      size: 11,
                      color: t.ink,
                      semanticLabel: semanticLabel,
                    ),
                  ],
                ),
    );
  }
}
