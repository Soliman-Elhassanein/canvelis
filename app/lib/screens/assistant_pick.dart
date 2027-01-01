import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../ai/chat_media.dart';
import '../canvas/render/pinned_card.dart';
import '../embeds/pdf_excerpt.dart';
import '../embeds/pdf_reading.dart';
import '../embeds/embed_bar.dart' show pinnedEmbedGroup;
import '../src/rust/api.dart' show EmbedKind;
import '../theme/brand.dart';

class AssistantPickTrigger extends StatelessWidget {
  const AssistantPickTrigger({super.key, required this.child});

  final Widget child;

  static bool hit(PointerDownEvent event) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, event.position, event.viewId);
    return result.path.any(
      (entry) => entry.target is RenderMetaData && (entry.target as RenderMetaData).metaData == AssistantPickTrigger,
    );
  }

  @override
  Widget build(BuildContext context) => TextFieldTapRegion(
    child: TapRegion(
      groupId: pinnedEmbedGroup,
      child: MetaData(metaData: AssistantPickTrigger, child: child),
    ),
  );
}

class AssistantPick {
  const AssistantPick({
    required this.panelKey,
    required this.selected,
    required this.add,
    required this.crop,
    this.pdfCrop,
    this.pdfText,
    required this.done,
  });

  final GlobalKey panelKey;
  final Set<int> Function() selected;
  final void Function(int id, String name) add;
  final ValueChanged<Uint8List> crop;
  final void Function(String label, Uint8List png)? pdfCrop;
  final void Function(String label, String text, Future<bool> Function() current)? pdfText;
  final VoidCallback done;
}

typedef PickCard = ({int id, String name, EmbedKind kind, bool damaged, Rect rect});
typedef _View = ({Rect panel, Rect controls, Rect bounds, double ratio, List<PickCard> cards});

class AssistantPickSurface extends StatefulWidget {
  const AssistantPickSurface({
    super.key,
    required this.request,
    required this.boundary,
    required this.finish,
    required this.cards,
    required this.sourceRevision,
    required this.changed,
    this.pan,
    this.reading,
    required this.canCapture,
  });

  final AssistantPick request;
  final GlobalKey boundary;
  final VoidCallback finish;
  final List<PickCard>? Function() cards;
  final BigInt? Function(int) sourceRevision;
  final bool changed;
  final PdfReading? Function(int)? reading;
  final bool Function() canCapture;
  final ValueChanged<Offset>? pan;

  @override
  State<AssistantPickSurface> createState() => _AssistantPickSurfaceState();
}

class _AssistantPickSurfaceState extends State<AssistantPickSurface> {
  final _plane = GlobalKey();
  final _bar = GlobalKey();
  final _notice = GlobalKey();
  final _reviewKey = GlobalKey();
  final _contacts = <int>{};
  final _outside = <int>{};
  PointerDownEvent? _down;
  _View? _start;
  BigInt? _revision;
  Rect? _drag;
  PickCard? _hover;
  bool _crop = false;
  bool _text = false;
  PdfExcerpt? _pdf;
  String? _review;
  ({String label, Uint8List bytes, OverlayPortalController overlay})? _snapshot;
  PickCard? _source;
  bool _encoding = false;
  bool _hint = false;
  String _message = '';
  int? _swipe;
  Timer? _timer;
  static const _unavailable = 'Choose an unobstructed area of visible handwriting.';

  void _explain(String message) {
    _timer?.cancel();
    _message = message;
    _hint = true;
    _timer = Timer(const Duration(milliseconds: 2400), () {
      setState(() => _hint = false);
      _timer = Timer(const Duration(milliseconds: 250), () => setState(() => _timer = null));
    });
  }

  @override
  void initState() {
    super.initState();
    GestureBinding.instance.pointerRouter.addGlobalRoute(_global);
  }

  void _global(PointerEvent event) {
    if (event is PointerDownEvent && !_contacts.contains(event.pointer)) {
      _outside.add(event.pointer);
      final review = _reviewKey.currentContext?.findRenderObject();
      if (review is RenderBox &&
          review.attached &&
          review.hasSize &&
          !_encoding &&
          (Offset.zero & review.size).contains(review.globalToLocal(event.position))) {
        return;
      }
    }
    if (event is PointerUpEvent || event is PointerCancelEvent) _outside.remove(event.pointer);
    if ((event is PointerDownEvent && !_contacts.contains(event.pointer)) ||
        event is PointerPanZoomStartEvent ||
        event is PointerSignalEvent) {
      if (_start != null || _swipe != null) setState(_cancel);
    }
  }

  void _cancel() {
    _swipe = null;
    _reset();
  }

  @override
  void didUpdateWidget(AssistantPickSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.request != oldWidget.request || (widget.changed && _snapshot == null)) _reset();
  }

  @override
  void dispose() {
    _timer?.cancel();
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_global);
    super.dispose();
  }

  void _reset() {
    _pdf = null;
    _source = null;
    _review = null;
    _snapshot = null;
    _start = null;
    _revision = null;
    _down = null;
    _drag = null;
    _hover = null;
    _encoding = false;
  }

  _View? _view() {
    final canvas = widget.boundary.currentContext?.findRenderObject();
    final cards = widget.cards();
    if (canvas is! RenderRepaintBoundary || !canvas.attached || cards == null) return null;
    Rect? local(GlobalKey key) {
      final box = key.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) return null;
      final rect = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
      final result = Rect.fromPoints(canvas.globalToLocal(rect.topLeft), canvas.globalToLocal(rect.bottomRight));
      return result.isFinite && !result.isEmpty ? result.inflate(24) : null;
    }

    final panel = local(widget.request.panelKey);
    final controls = local(_bar);
    final notice = local(_notice);
    if (_timer != null && notice == null) return null;
    if (panel == null || controls == null) return null;
    final media = MediaQuery.of(context);
    final bounds = (media.padding + media.viewInsets).deflateRect(Offset.zero & canvas.size);
    return (
      panel: panel,
      controls: notice == null ? controls : controls.expandToInclude(notice),
      bounds: bounds,
      ratio: media.devicePixelRatio,
      cards: cards,
    );
  }

  bool _valid(_View start) {
    if (!mounted || !identical(_start, start) || ModalRoute.of(context)?.isCurrent == false) return false;
    final now = _view();
    return now != null &&
        now.panel == start.panel &&
        now.controls == start.controls &&
        now.bounds == start.bounds &&
        now.ratio == start.ratio &&
        listEquals(start.cards, now.cards);
  }

  bool _free(_View view, Rect area) =>
      view.bounds.contains(area.topLeft) &&
      view.bounds.contains(area.bottomRight) &&
      !view.controls.overlaps(area) &&
      !view.panel.overlaps(area);

  PickCard? _hit(_View? view, Offset point) {
    if (view == null || !_free(view, Rect.fromCircle(center: point, radius: 1))) return null;
    for (final card in view.cards.reversed) {
      if (!card.rect.inflate(1).contains(point)) continue;
      if (!RRect.fromRectAndRadius(card.rect.deflate(1), pillRadius).contains(point)) return null;
      return card;
    }
    return null;
  }

  void _begin(PointerDownEvent event) {
    _contacts.add(event.pointer);
    if (_outside.isNotEmpty || _contacts.length != 1 || event.buttons != kPrimaryButton || _encoding) {
      setState(_cancel);
      return;
    }
    final view = _view();
    if (view == null || !_free(view, Rect.fromCircle(center: event.localPosition, radius: 1))) return;
    if (_review != null || _snapshot != null) {
      setState(_reset);
      return;
    }
    final card = _hit(view, event.localPosition);
    _revision = !_text && !_crop && card != null && _supported(card) ? widget.sourceRevision(card.id) : null;
    if (card != null && card.kind == EmbedKind.pdf && !card.damaged) {
      final lookup = widget.reading;
      final reading = lookup?.call(card.id);
      _source = card;
      _pdf = PdfExcerpt.start(
        reading,
        widget.boundary.currentContext!.findRenderObject()! as RenderBox,
        event.localPosition,
        () => reading != null && identical(lookup?.call(card.id), reading),
      );
    }
    _down = event;
    _start = view;
  }

  void _move(PointerEvent event) {
    if (_swipe == event.pointer) {
      widget.pan?.call(event.localDelta);
      return;
    }
    final down = _down;
    if (down == null || down.pointer != event.pointer) return;
    final at = event.localPosition;
    final touch = down.kind == PointerDeviceKind.touch;
    if (!_valid(_start!)) return setState(_reset);
    if ((at - down.localPosition).distance > (touch && !_crop && !_text ? 9 : 6)) {
      if (touch && !_crop && !_text) {
        setState(_reset);
        _swipe = event.pointer;
        widget.pan?.call(at - down.localPosition);
        return;
      }
      var rect = Rect.fromPoints(down.localPosition, at);
      if (_text && rect.height < 8) {
        rect = Rect.fromCenter(center: rect.center, width: rect.width, height: 26);
      }
      setState(() => _drag = rect);
    } else if (_drag != null) {
      setState(_reset);
    }
  }

  bool _clearPdf(_View view, Rect area) {
    final source = _source;
    if ((_text ? widget.request.pdfText == null : widget.request.pdfCrop == null) ||
        source == null ||
        !_free(view, area) ||
        !widget.canCapture()) {
      return false;
    }
    final safe = source.rect.deflate(14);
    return safe.contains(area.topLeft) &&
        safe.contains(area.bottomRight) &&
        !view.cards.any((other) => other != source && other.rect.inflate(cardShadowReach + 2).overlaps(area)) &&
        _pdf?.visible(widget.boundary.currentContext!.findRenderObject()! as RenderBox, area) == true;
  }

  void _up(PointerUpEvent event) {
    _contacts.remove(event.pointer);
    if (_swipe == event.pointer) _swipe = null;
    _move(event);
    if (_down?.pointer != event.pointer) return;
    final view = _start!;
    final area = _drag;
    final revision = _revision;
    final card = _hit(view, _down!.localPosition);
    _down = null;
    if (_text && area != null && _pdf != null) {
      final canvas = widget.boundary.currentContext?.findRenderObject();
      _pdf = canvas is RenderBox ? _pdf!.textRange(canvas, area) : null;
    }
    if (area != null &&
        area.shortestSide >= 8 &&
        _free(view, area) &&
        area.width * area.height < view.bounds.width * view.bounds.height * .9 &&
        (_clearPdf(view, area) ||
            (!_text && !view.cards.any((e) => e.rect.inflate(cardShadowReach + 2).overlaps(area)))) &&
        widget.canCapture()) {
      setState(() => _encoding = true);
      unawaited(_capture(view, area));
      return;
    }
    setState(_reset);
    if (area != null) {
      _explain(
        _text
            ? 'Select visible text on one page or two adjacent PDF pages.'
            : card?.kind == EmbedKind.pdf
            ? 'Choose an unobstructed area on one visible PDF page.'
            : _unavailable,
      );
      return;
    }
    if (card == null || card != _hit(view, event.localPosition)) return;
    if (card.kind == EmbedKind.pdf) {
      _explain('Drag to capture an area, or select text inside the PDF.');
    } else if (!_text && !_crop && _supported(card) && !widget.request.selected().contains(card.id)) {
      if (revision == null || widget.sourceRevision(card.id) != revision) return;
      widget.request.add(card.id, card.name);
    }
  }

  bool _supported(PickCard card) =>
      !card.damaged &&
      card.name.trim().isNotEmpty &&
      const {EmbedKind.visual, EmbedKind.page, EmbedKind.text}.contains(card.kind);

  Future<void> _capture(_View view, Rect area) async {
    final pdf = _pdf;
    final reviewed = _review;
    String? excerpt;
    Uint8List? png;
    ui.Image? full;
    ui.Image? crop;
    ui.Picture? picture;
    final frames = _CaptureFrames();
    try {
      if (!_valid(view) || !widget.canCapture() || (pdf != null && !_clearPdf(view, area))) return;
      final boundary = widget.boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final ratio = view.ratio;
      final pixels = Rect.fromLTRB(
        (area.left * ratio).ceilToDouble(),
        (area.top * ratio).ceilToDouble(),
        (area.right * ratio).floorToDouble(),
        (area.bottom * ratio).floorToDouble(),
      );
      if (pixels.isEmpty ||
          pixels.longestSide > 4096 ||
          pixels.width * pixels.height > 4000000 ||
          boundary.size.width * boundary.size.height * ratio * ratio > 16000000) {
        return;
      }
      final plane = _plane.currentContext?.findRenderObject();
      if (plane is! _PickPlaneRender) return;
      bool wanted() {
        try {
          return frames.active && _valid(view) && widget.canCapture() && (pdf == null || _clearPdf(view, area));
        } catch (_) {
          return false;
        }
      }

      frames.start(pixels.width.toInt() * pixels.height.toInt(), () {
        if (!wanted()) return null;
        final review = _reviewKey.currentContext?.findRenderObject();
        if (review == null) return plane.composite(boundary, pixels, ratio);
        if (reviewed == null || review is! _PickPlaneRender) return null;
        return review.withoutDecoration(() => plane.composite(boundary, pixels, ratio));
      });
      if (!wanted()) return;
      full = boundary.toImageSync(pixelRatio: ratio);
      final painted = Completer<void>();
      WidgetsBinding.instance.addPostFrameCallback((_) => painted.complete());
      await painted.future;
      if (!wanted()) return;
      final recorder = ui.PictureRecorder();
      final paint = Paint()..filterQuality = FilterQuality.none;
      Canvas(recorder).drawImageRect(full, pixels, Offset.zero & pixels.size, paint);
      picture = recorder.endRecording();
      crop = await picture.toImage(pixels.width.toInt(), pixels.height.toInt());
      if (!wanted()) return;
      if (pdf != null && _text) {
        final words = await pdf.text(area, ratio, pixels.topLeft, crop, wanted: wanted);
        if (words != null &&
            (reviewed == null || words == reviewed) &&
            await frames.matches(crop, pdf, wanted) &&
            wanted()) {
          excerpt = words;
        }
        return;
      }
      final data = await crop.toByteData(format: ui.ImageByteFormat.png);
      if (data != null &&
          data.lengthInBytes <= (pdf == null ? 8000000 : ChatMedia.maxImageBytes) &&
          await frames.matches(crop, null, wanted) &&
          wanted()) {
        png = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      }
    } catch (_) {
      return;
    } finally {
      frames.stop();
      picture?.dispose();
      full?.dispose();
      crop?.dispose();
      if (mounted && identical(_start, view) && reviewed != null) {
        setState(_reset);
        if (excerpt == null || pdf == null) {
          _explain('Select the text again.');
        } else {
          widget.request.pdfText?.call('${pdf.label} · text', excerpt, pdf.current);
        }
      } else if (mounted && identical(_start, view) && excerpt != null) {
        setState(() {
          _review = excerpt;
          _encoding = false;
        });
      } else if (mounted && identical(_start, view)) {
        if (png == null && _valid(view)) _explain(_text ? 'Cannot verify this text. Try Crop instead.' : _unavailable);
        final bytes = png;
        setState(() {
          _reset();
          if (bytes != null) {
            _crop = false;
            if (pdf != null) {
              _snapshot = (
                label: '${pdf.label} · snapshot',
                bytes: bytes.asUnmodifiableView(),
                overlay: OverlayPortalController()..show(),
              );
            }
          }
        });
        if (bytes != null && pdf == null) widget.request.crop(bytes);
      }
    }
  }

  void _addExcerpt() {
    final view = _start;
    final area = _drag;
    if (_encoding || view == null || area == null || _pdf == null || _review == null) return;
    setState(() => _encoding = true);
    unawaited(_capture(view, area));
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BrandTokens.of(context);
    final selected = widget.request.selected();
    return Positioned.fill(
      child: Stack(
        fit: StackFit.expand,
        children: [
          MouseRegion(
            cursor: SystemMouseCursors.precise,
            onHover: (e) {
              final card = _hit(_view(), e.localPosition);
              if (card != _hover) setState(() => _hover = card);
            },
            onExit: (_) => setState(() => _hover = null),
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _begin,
              onPointerMove: _move,
              onPointerUp: _up,
              onPointerCancel: (e) {
                _contacts.remove(e.pointer);
                setState(_cancel);
              },
              child: _PickPlane(
                key: _plane,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CustomPaint(
                      painter: _encoding
                          ? null
                          : _Outlines(
                              [
                                for (final card in widget.cards() ?? <PickCard>[])
                                  if (selected.contains(card.id)) card.rect,
                              ],
                              _hover?.rect,
                              tokens.accent,
                            ),
                    ),
                    if (_drag case final area? when !_encoding)
                      Positioned.fromRect(
                        rect: area,
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: quoteColor.withAlpha(28),
                              border: Border.all(color: quoteColor, width: 2),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.topLeft,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Material(
                  key: _bar,
                  color: tokens.surface,
                  borderRadius: BorderRadius.circular(14),
                  elevation: 3,
                  child: Wrap(
                    children: [
                      if (widget.request.pdfText != null)
                        TextButton(
                          onPressed: () => setState(() {
                            _cancel();
                            _crop = false;
                            _text = !_text;
                          }),
                          child: Text('PDF text', style: TextStyle(color: _text ? tokens.accent : tokens.ink)),
                        ),
                      TextButton.icon(
                        onPressed: () {
                          setState(() {
                            _cancel();
                            _text = false;
                            _crop = !_crop;
                          });
                        },
                        icon: Icon(Icons.crop, color: _crop ? tokens.accent : tokens.ink),
                        label: const Text('Crop'),
                      ),
                      TextButton(onPressed: widget.finish, child: const Text('Done')),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_snapshot case final shot?)
            OverlayPortal(
              controller: shot.overlay,
              overlayChildBuilder: (context) {
                final media = MediaQuery.of(context);
                final insets = media.padding + media.viewInsets;
                return Positioned.fill(
                  child: Padding(
                    padding: insets + const EdgeInsets.all(8),
                    child: LayoutBuilder(
                      builder: (context, bounds) {
                        if (bounds.biggest.isEmpty) return const SizedBox.shrink();
                        return Padding(
                          padding: EdgeInsets.only(top: (bounds.maxHeight - 240).clamp(0.0, 80.0)),
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: _SnapshotReview(
                                key: ValueKey((shot.bytes, bounds.biggest, insets)),
                                label: shot.label,
                                bytes: shot.bytes,
                                cancel: () => setState(_reset),
                                add: () {
                                  if (!mounted || !identical(shot.bytes, _snapshot?.bytes)) return;
                                  if (!context.mounted || ModalRoute.isCurrentOf(context) != true) return;
                                  setState(_reset);
                                  widget.request.pdfCrop?.call(shot.label, shot.bytes);
                                },
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                );
              },
              child: const SizedBox.shrink(),
            ),
          if (_review case final words? when !_encoding)
            Positioned(
              left: 8,
              top: 88,
              child: _PickPlane(
                key: _reviewKey,
                child: Material(
                  color: tokens.surface,
                  borderRadius: BorderRadius.circular(12),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: MediaQuery.sizeOf(context).width.clamp(16, 340) - 16,
                      maxHeight: 160,
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TextButton(onPressed: _addExcerpt, child: const Text('Add excerpt')),
                          Padding(padding: const EdgeInsets.all(8), child: Text(words)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (_timer != null)
            IgnorePointer(
              child: SafeArea(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: AnimatedOpacity(
                    opacity: _hint ? 1 : 0,
                    duration: const Duration(milliseconds: 250),
                    child: Container(
                      margin: const EdgeInsets.fromLTRB(16, 68, 16, 16),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(color: tokens.ink, borderRadius: BorderRadius.circular(14)),
                      child: Text(
                        _message,
                        key: _notice,
                        style: TextStyle(color: tokens.surface),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SnapshotReview extends StatefulWidget {
  const _SnapshotReview({
    super.key,
    required this.label,
    required this.bytes,
    required this.cancel,
    required this.add,
  });

  final String label;
  final Uint8List bytes;
  final VoidCallback cancel;
  final VoidCallback add;

  @override
  State<_SnapshotReview> createState() => _SnapshotReviewState();
}

class _SnapshotReviewState extends State<_SnapshotReview> {
  bool _shown = false;

  @override
  Widget build(BuildContext context) => Material(
    color: BrandTokens.of(context).surface,
    borderRadius: BorderRadius.circular(12),
    child: SizedBox(
      width: 300,
      height: 240,
      child: Column(
        children: [
          SizedBox(
            height: 28,
            child: FittedBox(fit: BoxFit.scaleDown, child: Text(widget.label, maxLines: 1)),
          ),
          Expanded(
            child: Image.memory(
              widget.bytes,
              key: const ValueKey('pdf-snapshot'),
              fit: BoxFit.contain,
              frameBuilder: (context, child, frame, _) {
                if (frame != null && !_shown) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && !_shown) setState(() => _shown = true);
                  });
                }
                return child;
              },
            ),
          ),
          SizedBox(
            height: 48,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextButton(onPressed: widget.cancel, child: const Text('Cancel')),
                  FilledButton(onPressed: _shown ? widget.add : null, child: const Text('Add snapshot')),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _CaptureFrames {
  final _screens = <Future<ByteData?>>[];
  bool _active = true;
  int _pixels = 0;

  bool get active => _active;

  void start(int pixels, ui.Image? Function() sample) {
    if (!_active) return;
    if (_screens.length >= 12 || _pixels + pixels > 16000000) return stop();
    _pixels += pixels;
    try {
      final image = sample();
      if (image == null) return stop();
      if (image.width * image.height != pixels) {
        image.dispose();
        return stop();
      }
      _screens.add(_read(image));
      WidgetsBinding.instance.addPostFrameCallback((_) => start(pixels, sample));
    } catch (_) {
      stop();
    }
  }

  Future<ByteData?> _read(ui.Image image) async {
    try {
      return await image.toByteData();
    } catch (_) {
      return null;
    } finally {
      image.dispose();
    }
  }

  Future<bool> matches(ui.Image crop, PdfExcerpt? pdf, bool Function() valid) async {
    if (!_active || !valid()) return false;
    final batch = PdfBatch();
    if (pdf != null && !await pdf.current(batch: batch, wanted: valid)) return false;
    if (!_active || !valid()) return false;
    final source = await crop.toByteData();
    if (source == null) return false;
    final expected = Uint8List.sublistView(source);
    for (var i = 0; i < _screens.length; i++) {
      final screen = await _screens[i];
      if (screen == null || !listEquals(Uint8List.sublistView(screen), expected)) return false;
    }
    return _active && valid() && batch.current();
  }

  void stop() {
    _active = false;
    _screens.clear();
  }
}

class _PickPlane extends RepaintBoundary {
  const _PickPlane({required super.key, required super.child});

  @override
  RenderRepaintBoundary createRenderObject(BuildContext context) => _PickPlaneRender();
}

class _PickPlaneRender extends RenderRepaintBoundary {
  @override
  OffsetLayer updateCompositedLayer({required OffsetLayer? oldLayer}) => oldLayer ?? OpacityLayer(alpha: 255);

  ui.Image? withoutDecoration(ui.Image? Function() sample) {
    final decoration = layer;
    if (!attached || decoration is! OpacityLayer || decoration.alpha != 255 || !decoration.attached) return null;
    decoration.alpha = 0;
    try {
      return sample();
    } finally {
      decoration.alpha = 255;
    }
  }

  ui.Image? composite(RenderRepaintBoundary canvas, Rect pixels, double ratio) {
    final view = owner?.rootNode;
    if (!attached || !canvas.attached || view is! RenderView || view != canvas.owner?.rootNode) return null;
    final selection = layer;
    if (selection is! OpacityLayer || selection.alpha != 255 || !selection.attached) return null;
    ContainerLayer root = selection;
    while (root.parent != null) {
      root = root.parent!;
    }
    if (root is! TransformLayer || !root.attached) return null;
    final transform = canvas.getTransformTo(view);
    final origin = MatrixUtils.transformPoint(transform, Offset.zero);
    if (!origin.isFinite || origin.dx != origin.dx.round() || origin.dy != origin.dy.round()) return null;
    final expected = Matrix4.diagonal3Values(ratio, ratio, 1)..setTranslationRaw(origin.dx, origin.dy, 0);
    if (transform != expected) return null;
    final bounds = pixels.shift(origin);
    if (!(Offset.zero & view.flutterView.physicalSize).contains(bounds.topLeft) ||
        !(Offset.zero & view.flutterView.physicalSize).contains(bounds.bottomRight)) {
      return null;
    }
    final scene = root;
    return withoutDecoration(() => scene.toImageSync(bounds));
  }
}

class _Outlines extends CustomPainter {
  _Outlines(this.selected, this.hover, this.color);
  final List<Rect> selected;
  final Rect? hover;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = color;
    for (final rect in selected) {
      canvas.drawRect(rect, paint);
    }
    if (hover case final rect?) {
      for (final metric in (Path()..addRect(rect.inflate(4).intersect(Offset.zero & size))).computeMetrics()) {
        for (double start = 0; start < metric.length; start += 10) {
          canvas.drawPath(metric.extractPath(start, start + 6), paint);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_Outlines old) => !listEquals(selected, old.selected) || hover != old.hover || color != old.color;
}
