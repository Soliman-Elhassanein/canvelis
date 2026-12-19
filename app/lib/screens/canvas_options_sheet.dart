import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart';
import '../settings.dart';
import '../src/rust/api.dart' show CanvasSpaceInfo, CoverSpecOut, PaperPattern, PaperSpecOut, SpaceKind;
import 'image_import.dart';
import 'paper_cover_controls.dart';
import '../theme/brand.dart';

/// The Paper or Cover section of the inspector: the same controls as Canvas options, without a header.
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

/// Gives the paper in use [pattern]: the active page's on a canvas of [pages], else the canvas's.
/// Null when it was set, else why it was not.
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

  /// Reads and sets the paper and cover.
  final RustEngine engine;
  final String canvasTitle;
  final Map<int, ui.Image> assetImages;

  /// The paper or cover changed.
  final VoidCallback onMutated;

  /// Changes when the paper or cover may have changed outside this section.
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
  String? _paperImageError;
  bool _pickingPaperImage = false;
  String? _paperFileName;
  String? _coverImageError;
  bool _pickingCoverImage = false;
  ui.Image? _localCoverPreview;

  @override
  void initState() {
    super.initState();
    _syncFromCore();
  }

  @override
  void dispose() {
    _localCoverPreview?.dispose();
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
      _paperImageError = err;
      _syncFromCore();
    });
    if (err == null) {
      widget.onMutated();
    }
  }

  void _updateCover(CoverSpecOut next) {
    final err = widget.engine.setCover(next);
    setState(() {
      _coverImageError = err;
      if (next.imageAssetId == null) {
        _localCoverPreview?.dispose();
        _localCoverPreview = null;
      }
      _info = widget.engine.canvasSpaceInfo();
    });
    if (err == null) {
      widget.onMutated();
    }
  }

  Future<void> _importPaperImage() async {
    if (_pickingPaperImage) return;
    setState(() {
      _pickingPaperImage = true;
      _paperImageError = null;
    });
    final res = await pickAndPrepareImage(
      maxDimensionPx: 2400,
      pickImagePath: widget.pickImagePath,
    );
    if (!mounted) return;
    if (res.asset == null) {
      setState(() {
        _pickingPaperImage = false;
        _paperImageError = res.error;
      });
      return;
    }
    try {
      final assetId = widget.engine.registerImageAsset(
        res.asset!.bytes,
        widthPx: res.asset!.widthPx,
        heightPx: res.asset!.heightPx,
        mimeIsJpeg: res.asset!.mimeIsJpeg,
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
      final err = widget.engine.setPaper(next, allPages: _applyAllPages);
      if (!mounted) return;
      setState(() {
        _pickingPaperImage = false;
        _paperFileName = res.asset!.fileName;
        _paperImageError = err;
        _syncFromCore();
      });
      if (err == null) widget.onMutated();
    } catch (error) {
      if (mounted) {
        setState(() {
          _pickingPaperImage = false;
          _paperImageError = error.toString();
        });
      }
    }
  }

  Future<void> _importCoverImage() async {
    if (_pickingCoverImage) return;
    setState(() {
      _pickingCoverImage = true;
      _coverImageError = null;
    });
    final res = await pickAndPrepareImage(
      maxDimensionPx: 1800,
      pickImagePath: widget.pickImagePath,
    );
    if (!mounted) return;
    if (res.asset == null) {
      setState(() {
        _pickingCoverImage = false;
        _coverImageError = res.error;
      });
      return;
    }
    try {
      final decoded = await decodeUiImage(res.asset!.bytes);
      final assetId = widget.engine.registerImageAsset(
        res.asset!.bytes,
        widthPx: res.asset!.widthPx,
        heightPx: res.asset!.heightPx,
        mimeIsJpeg: res.asset!.mimeIsJpeg,
      );
      final next = CoverSpecOut(
        hasCover: true,
        builtInDesign: null,
        showTitle: _info.cover.showTitle,
        imageAssetId: assetId,
      );
      final err = widget.engine.setCover(next);
      if (!mounted) {
        decoded?.dispose();
        return;
      }
      setState(() {
        _pickingCoverImage = false;
        _localCoverPreview?.dispose();
        _localCoverPreview = decoded;
        _coverImageError = err;
        _info = widget.engine.canvasSpaceInfo();
      });
      if (err == null) widget.onMutated();
    } catch (error) {
      if (mounted) {
        setState(() {
          _pickingCoverImage = false;
          _coverImageError = error.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isPages = _info.spaceKind == SpaceKind.pages;
    final coverAssetId = _info.cover.imageAssetId;
    final coverPreview = _localCoverPreview ??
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
                  imageError: _paperImageError,
                  pickingImage: _pickingPaperImage,
                  importedFileName: _paperFileName,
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
                    imageError: _coverImageError,
                    pickingImage: _pickingCoverImage,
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
