import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'image_import.dart';
import 'paper_cover_controls.dart';
import '../theme/brand.dart';

/// The Paper or Cover section of the inspector: the same controls as Canvas options, without a header.
Widget canvasOptionsSection({
  required String canvasTitle,
  required Map<int, ui.Image> assetImages,
  required VoidCallback onMutated,
  required bool cover,
  Future<String?> Function()? pickImagePath,
}) => _CanvasOptionsBody(
  key: ValueKey(cover ? 'cover-section' : 'paper-section'),
  canvasTitle: canvasTitle,
  assetImages: assetImages,
  onMutated: onMutated,
  onClose: () {},
  pickImagePath: pickImagePath,
  embedded: true,
  showPaper: !cover,
  showCover: cover,
);

class _CanvasOptionsBody extends StatefulWidget {
  const _CanvasOptionsBody({
    super.key,
    required this.canvasTitle,
    required this.assetImages,
    required this.onMutated,
    required this.onClose,
    this.pickImagePath,
    this.embedded = false,
    this.showPaper = true,
    this.showCover = true,
  });

  final String canvasTitle;
  final Map<int, ui.Image> assetImages;
  final VoidCallback onMutated;
  final VoidCallback onClose;
  final Future<String?> Function()? pickImagePath;
  final bool embedded;
  final bool showPaper;
  final bool showCover;

  @override
  State<_CanvasOptionsBody> createState() => _CanvasOptionsBodyState();
}

class _CanvasOptionsBodyState extends State<_CanvasOptionsBody> {
  late core.CanvasSpaceInfo _info;
  late core.PaperSpecOut _paper;
  bool _applyAllPages = false;
  String? _infiniteZoomError;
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

  void _syncFromCore() {
    _info = core.canvasSpaceInfo();
    final pages = core.listPages();
    if (_info.spaceKind == core.SpaceKind.pages && pages.isNotEmpty) {
      final idx = _info.activePageIndex.clamp(0, pages.length - 1);
      _paper = pages[idx].paper;
    } else {
      _paper = _info.defaultPaper;
    }
  }

  void _toggleInfiniteZoom(bool enable) {
    final err = core.setInfiniteZoom(enable: enable);
    setState(() {
      _infiniteZoomError = err;
      _info = core.canvasSpaceInfo();
    });
    if (err == null) {
      widget.onMutated();
    }
  }

  void _updatePaper(core.PaperSpecOut next) {
    final err = core.setPaper(spec: next, allPages: _applyAllPages);
    setState(() {
      _paperImageError = err;
      _syncFromCore();
    });
    if (err == null) {
      widget.onMutated();
    }
  }

  void _updateCover(core.CoverSpecOut next) {
    final err = core.setCover(cover: next);
    setState(() {
      _coverImageError = err;
      if (next.imageAssetId == null) {
        _localCoverPreview?.dispose();
        _localCoverPreview = null;
      }
      _info = core.canvasSpaceInfo();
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
      final assetId = core.registerImageAsset(
        bytes: res.asset!.bytes,
        widthPx: res.asset!.widthPx,
        heightPx: res.asset!.heightPx,
        mimeIsJpeg: res.asset!.mimeIsJpeg,
      );
      final next = core.PaperSpecOut(
        pattern: core.PaperPattern.customImage,
        paperColor: _paper.paperColor,
        basePattern: _paper.basePattern,
        spacingMm: _paper.spacingMm,
        marginEnabled: _paper.marginEnabled,
        marginMm: _paper.marginMm,
        lineColor: _paper.lineColor,
        imageAssetId: assetId,
        imageCoverFit: _paper.imageCoverFit,
      );
      final err = core.setPaper(spec: next, allPages: _applyAllPages);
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
      final assetId = core.registerImageAsset(
        bytes: res.asset!.bytes,
        widthPx: res.asset!.widthPx,
        heightPx: res.asset!.heightPx,
        mimeIsJpeg: res.asset!.mimeIsJpeg,
      );
      final next = core.CoverSpecOut(
        hasCover: true,
        builtInDesign: null,
        showTitle: _info.cover.showTitle,
        imageAssetId: assetId,
      );
      final err = core.setCover(cover: next);
      if (!mounted) {
        decoded?.dispose();
        return;
      }
      setState(() {
        _pickingCoverImage = false;
        _localCoverPreview?.dispose();
        _localCoverPreview = decoded;
        _coverImageError = err;
        _info = core.canvasSpaceInfo();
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
    final isPages = _info.spaceKind == core.SpaceKind.pages;
    final coverAssetId = _info.cover.imageAssetId;
    final coverPreview = _localCoverPreview ??
        (coverAssetId != null ? widget.assetImages[coverAssetId] : null);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.embedded) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Canvas options',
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
                  icon: Icon(
                    Icons.close,
                    color: BrandTokens.of(context).ink,
                    semanticLabel: 'Close canvas options',
                  ),
                  onPressed: widget.onClose,
                ),
              ],
            ),
          ),
          Divider(height: 1, color: BrandTokens.of(context).line),
        ],
        _scrollable(
          widget.embedded,
          const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          Column(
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
                      Padding(
                        padding: EdgeInsets.only(top: 2),
                        child: Icon(Icons.lock_outline, size: 18, color: BrandTokens.of(context).graphite),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              isPages ? 'Space: Pages' : 'Space: Infinite space',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: BrandTokens.of(context).ink,
                              ),
                            ),
                            if (isPages) ...[
                              const SizedBox(height: 2),
                              Text(
                                'Size: ${describePageDimensions(_info.pageWidthMm, _info.pageHeightMm)}',
                                style: TextStyle(fontSize: 13, color: BrandTokens.of(context).ink),
                              ),
                            ],
                            const SizedBox(height: 2),
                            Text(
                              'Fixed when this canvas was created.',
                              style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  key: const ValueKey('infinite-zoom-switch'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    'Infinite zoom',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
                  ),
                  subtitle: Text(
                    'Off uses -10× to 16× zoom. On unlocks unlimited zoom.',
                    style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
                  ),
                  activeThumbColor: BrandTokens.of(context).ink,
                  value: _info.infiniteZoom,
                  onChanged: _toggleInfiniteZoom,
                ),
                if (_infiniteZoomError != null) ...[
                  Container(
                    key: const ValueKey('infinite-zoom-blocked-banner'),
                    padding: const EdgeInsets.all(10),
                    margin: const EdgeInsets.only(bottom: 8),
                    decoration: BoxDecoration(
                      color: BrandTokens.of(context).desk,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: BrandTokens.of(context).danger),
                    ),
                    child: Text(
                      _infiniteZoomError!,
                      style: TextStyle(fontSize: 13, color: BrandTokens.of(context).danger),
                    ),
                  ),
                ],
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

/// The body's own scroll when shown alone; plain content when the inspector scrolls for it.
Widget _scrollable(bool embedded, EdgeInsetsGeometry padding, Widget child) => embedded
    ? Padding(padding: padding, child: child)
    : Flexible(child: SingleChildScrollView(padding: padding, child: child));
