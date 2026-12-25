import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart';
import '../settings.dart';
import '../src/rust/api.dart' show CanvasSpaceInfo, CoverSpecOut, PaperPattern, PaperSpecOut, SpaceKind;
import 'image_pick_slot.dart';
import 'paper_cover_controls.dart';
import '../theme/brand.dart';

Widget canvasOptionsSection({
  required RustEngine engine,
  required String canvasTitle,
  required Map<int, ui.Image> assetImages,
  required VoidCallback onMutated,
  required int revision,
  required bool cover,
  Future<String?> Function()? pickImagePath,
}) => _CanvasOptionsBody(
  key: ValueKey(cover ? 'cover-section' : 'paper-section'),
  engine: engine,
  canvasTitle: canvasTitle,
  assetImages: assetImages,
  onMutated: onMutated,
  revision: revision,
  pickImagePath: pickImagePath,
  showPaper: !cover,
  showCover: cover,
);

String? setPaperPattern(RustEngine engine, PaperPattern pattern, {required bool pages}) {
  final info = engine.canvasSpaceInfo();
  final current = pages && info.pageCount > 0
      ? engine.listPages()[info.activePageIndex.clamp(0, info.pageCount - 1)].paper
      : info.defaultPaper;
  return engine.setPaper(paperWithPattern(current, pattern), allPages: !pages);
}

class _CanvasOptionsBody extends StatefulWidget {
  const _CanvasOptionsBody({
    super.key,
    required this.engine,
    required this.canvasTitle,
    required this.assetImages,
    required this.onMutated,
    required this.revision,
    this.pickImagePath,
    this.showPaper = true,
    this.showCover = true,
  });

  final RustEngine engine;
  final String canvasTitle;
  final Map<int, ui.Image> assetImages;

  final VoidCallback onMutated;

  final int revision;
  final Future<String?> Function()? pickImagePath;
  final bool showPaper;
  final bool showCover;

  @override
  State<_CanvasOptionsBody> createState() => _CanvasOptionsBodyState();
}

class _CanvasOptionsBodyState extends State<_CanvasOptionsBody> {
  late CanvasSpaceInfo _info;
  late PaperSpecOut _paper;
  bool _applyAllPages = false;
  final _paperPick = ImagePickSlot(maxDimensionPx: 2400, decodePreview: false);
  final _coverPick = ImagePickSlot(maxDimensionPx: 1800);

  @override
  void initState() {
    super.initState();
    _syncFromCore();
  }

  @override
  void dispose() {
    _paperPick.dispose();
    _coverPick.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_CanvasOptionsBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.revision != oldWidget.revision) _syncFromCore();
  }

  void _syncFromCore() {
    _info = widget.engine.canvasSpaceInfo();
    final pages = widget.engine.listPages();
    if (_info.spaceKind == SpaceKind.pages && pages.isNotEmpty) {
      final idx = _info.activePageIndex.clamp(0, pages.length - 1);
      _paper = pages[idx].paper;
    } else {
      _paper = _info.defaultPaper;
    }
  }

  void _updatePaper(PaperSpecOut next) {
    final err = widget.engine.setPaper(next, allPages: _applyAllPages);
    setState(() {
      _paperPick.supersede();
      _paperPick.error = err;
      _syncFromCore();
    });
    if (err == null) {
      widget.onMutated();
    }
  }

  void _updateCover(CoverSpecOut next) {
    final err = widget.engine.setCover(next);
    setState(() {
      _coverPick.supersede();
      _coverPick.error = err;
      if (err == null && next.imageAssetId == null) {
        _coverPick.clearPreview();
      }
      _info = widget.engine.canvasSpaceInfo();
    });
    if (err == null) {
      widget.onMutated();
    }
  }

  Future<void> _importPaperImage() async {
    final accepted = await _paperPick.pick(
      mounted: () => mounted,
      setState: setState,
      pickImagePath: widget.pickImagePath,
      apply: (picked) {
        final assetId = widget.engine.registerImageAsset(
          picked.bytes,
          widthPx: picked.widthPx,
          heightPx: picked.heightPx,
          mimeIsJpeg: picked.mimeIsJpeg,
        );
        final next = PaperSpecOut(
          pattern: PaperPattern.customImage,
          paperColor: _paper.paperColor,
          basePattern: _paper.basePattern,
          spacingMm: _paper.spacingMm,
          marginEnabled: _paper.marginEnabled,
          marginMm: _paper.marginMm,
          lineColor: _paper.lineColor,
          imageAssetId: assetId,
          imageCoverFit: _paper.imageCoverFit,
        );
        return widget.engine.setPaper(next, allPages: _applyAllPages);
      },
      onAccepted: _syncFromCore,
    );
    if (accepted && mounted) widget.onMutated();
  }

  Future<void> _importCoverImage() async {
    final accepted = await _coverPick.pick(
      mounted: () => mounted,
      setState: setState,
      pickImagePath: widget.pickImagePath,
      apply: (picked) {
        final assetId = widget.engine.registerImageAsset(
          picked.bytes,
          widthPx: picked.widthPx,
          heightPx: picked.heightPx,
          mimeIsJpeg: picked.mimeIsJpeg,
        );
        final next = CoverSpecOut(
          hasCover: true,
          builtInDesign: null,
          showTitle: _info.cover.showTitle,
          imageAssetId: assetId,
        );
        return widget.engine.setCover(next);
      },
      onAccepted: () => _info = widget.engine.canvasSpaceInfo(),
    );
    if (accepted && mounted) widget.onMutated();
  }

  @override
  Widget build(BuildContext context) {
    final isPages = _info.spaceKind == SpaceKind.pages;
    final coverAssetId = _info.cover.imageAssetId;
    final coverPreview = _coverPick.preview ??
        (coverAssetId != null ? widget.assetImages[coverAssetId] : null);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.showPaper) ...[
                Container(
                  key: const ValueKey('locked-structure-card'),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: BrandTokens.of(context).desk,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: BrandTokens.of(context).line),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: _CanvasFact(
                        label: 'Canvas space',
                        value: isPages
                            ? describePageDimensions(_info.pageWidthMm, _info.pageHeightMm)
                            : 'Infinite space',
                      )),
                      const SizedBox(width: 12),
                      Expanded(child: _CanvasFact(
                        label: 'Zoom range',
                        value: _info.infiniteZoom ? 'Infinite' : '1/10× to 16×',
                      )),
                    ],
                  ),
                ),
                Divider(height: 20, color: BrandTokens.of(context).line),
                if (isPages && _info.pageCount > 1) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Apply paper to',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: BrandTokens.of(context).ink,
                          ),
                        ),
                      ),
                      OutlinedButton(
                        key: const ValueKey('paper-scope-current'),
                        onPressed: () => setState(() => _applyAllPages = false),
                        style: _scopeStyle(!_applyAllPages),
                        child: const Text('Current page'),
                      ),
                      const SizedBox(width: 6),
                      OutlinedButton(
                        key: const ValueKey('paper-scope-all'),
                        onPressed: () => setState(() => _applyAllPages = true),
                        style: _scopeStyle(_applyAllPages),
                        child: const Text('All pages'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
                PaperPickerControls(
                  spec: _paper,
                  allowImageBackground: isPages,
                  allowMargin: isPages,
                  onChanged: _updatePaper,
                  onPickImage: _importPaperImage,
                  imageError: _paperPick.error,
                  pickingImage: _paperPick.picking,
                  importedFileName: _paperPick.asset?.fileName,
                ),
                ],
                if (isPages && widget.showCover) ...[
                  if (widget.showPaper) Divider(height: 24, color: BrandTokens.of(context).line),
                  CoverPickerControls(
                    cover: _info.cover,
                    title: widget.canvasTitle,
                    coverImage: coverPreview,
                    onChanged: _updateCover,
                    onPickImage: _importCoverImage,
                    imageError: _coverPick.error,
                    pickingImage: _coverPick.picking,
                  ),
                ],
              ],
            ),
        ),
      ],
    );
  }

  ButtonStyle _scopeStyle(bool selected) => OutlinedButton.styleFrom(
    visualDensity: VisualDensity.standard,
    minimumSize: const Size(64, 48),
    padding: const EdgeInsets.symmetric(horizontal: 10),
    backgroundColor: selected ? BrandTokens.of(context).desk : BrandTokens.of(context).surface,
    foregroundColor: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).ink,
    side: BorderSide(
      color: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).line,
      width: selected ? 1.5 : 1.0,
    ),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
  );
}


class _CanvasFact extends StatelessWidget {
  const _CanvasFact({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final tokens = BrandTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 12, color: tokens.graphite)),
        Text(value, style: TextStyle(fontWeight: FontWeight.w600, color: tokens.ink)),
      ],
    );
  }
}
