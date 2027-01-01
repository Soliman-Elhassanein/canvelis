import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../input.dart';
import '../kit/buttons.dart';
import '../theme/brand.dart';

class CanvasPicker extends StatefulWidget {
  const CanvasPicker({super.key, required this.boundary, required this.prepared, required this.navigate,
      required this.canvasChanged, required this.fitAll, required this.finish, required this.failed});

  final ValueChanged<InputSample> navigate;
  final VoidCallback fitAll;
  final GlobalKey boundary;
  final bool prepared;
  final bool canvasChanged;
  final ValueChanged<int?> finish;
  final VoidCallback failed;

  @override
  State<CanvasPicker> createState() => _CanvasPickerState();
}

class _CanvasPickerState extends State<CanvasPicker> {
  final _bar = GlobalKey();
  final _focus = FocusNode();
  ui.Image? _image;
  ByteData? _pixels;
  late double _ratio;
  int? _owner;
  Offset? _point;
  Offset? _pendingPick;
  bool _done = false;
  Timer? _deadline;
  final _touches = <int, Offset>{};
  double _scale = 1;
  bool _refreshing = false;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    _focus.requestFocus();
    _prepare();
  }

  @override
  void didUpdateWidget(CanvasPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.prepared || widget.canvasChanged) _prepare();
  }

  void _prepare() {
    if (widget.prepared) {
      _refreshing = true;
      final revision = ++_revision;
      _deadline?.cancel();
      _deadline = Timer(const Duration(milliseconds: 1500), _fail);
      WidgetsBinding.instance.addPostFrameCallback((_) => _capture(revision));
    }
  }

  Future<void> _capture(int revision) async {
    if (!mounted || _done || revision != _revision) return;
    ui.Image? image;
    try {
      final boundary = widget.boundary.currentContext?.findRenderObject();
      if (boundary is! RenderRepaintBoundary) return _fail();
      _ratio = MediaQuery.devicePixelRatioOf(context);
      image = await boundary.toImage(pixelRatio: _ratio);
      if (!mounted || _done || revision != _revision) return;
      final bytes = await image.toByteData();
      if (!mounted || _done || revision != _revision) return;
      if (bytes == null) return _fail();
      _deadline?.cancel();
      setState(() {
        _image?.dispose();
        _refreshing = false;
        _image = image;
        _pixels = bytes;
      });
      image = null;
      if (_pendingPick case final at?) _finish(_sample(at));
    } catch (_) {
      if (mounted && revision == _revision) _fail();
    } finally {
      image?.dispose();
    }
  }

  void _fail() => _finish(null, failed: true);

  void _finish(int? color, {bool failed = false}) {
    if (_done) return;
    _done = true;
    _deadline?.cancel();
    if (failed) {
      widget.failed();
    } else {
      widget.finish(color);
    }
  }

  @override
  void dispose() {
    _deadline?.cancel();
    _owner = null;
    _focus.dispose();
    _image?.dispose();
    super.dispose();
  }

  bool _overCanvas(Offset at) {
    final box = context.findRenderObject()! as RenderBox;
    if (!(Offset.zero & box.size).contains(at)) return false;
    final bar = _bar.currentContext!.findRenderObject()! as RenderBox;
    return !bar.paintBounds.shift(bar.localToGlobal(Offset.zero, ancestor: box)).contains(at);
  }

  int? _sample(Offset at) {
    final image = _image;
    if (image == null || !_overCanvas(at)) return null;
    final x = (at.dx * _ratio).floor();
    final y = (at.dy * _ratio).floor();
    if (x < 0 || y < 0 || x >= image.width || y >= image.height) return null;
    final rgba = _pixels!.getUint32((y * image.width + x) * 4);
    return (rgba & 255) == 255 ? 0xff000000 | (rgba >> 8) : null;
  }

  void _preview(PointerEvent event) {
    if (!mounted || _done || _pendingPick != null || _owner != null && event.pointer != _owner) return;
    setState(() => _point = event.localPosition);
  }

  void _navigate(InputSample sample) {
    if (!mounted || _done) return;
    widget.navigate(sample);
    if (sample.kind != InputKind.touchpadEnd) _refresh();
  }

  void _refresh() {
    setState(() => _refreshing = true);
    _prepare();
  }

  void _down(PointerDownEvent event) {
    if (!mounted || _done || _pendingPick != null || event.buttons != kPrimaryButton) return;
    if (event.kind == PointerDeviceKind.touch) {
      _touches[event.pointer] = event.localPosition;
      if (_touches.length > 1) {
        if (_touches.containsKey(_owner)) {
          _owner = null;
          setState(() => _point = null);
        }
        return;
      }
    }
    if (_owner != null) return;
    _owner = event.pointer;
    _preview(event);
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer == _owner) _preview(event);
    if (!_touches.containsKey(event.pointer)) return;
    final before = _touches.values.take(2).toList();
    _touches[event.pointer] = event.localPosition;
    if (before.length < 2) return;
    final after = _touches.values.take(2).toList();
    final center = (after.first + after.last) / 2;
    final delta = center - (before.first + before.last) / 2;
    final old = (before.first - before.last).distance;
    final distance = (after.first - after.last).distance;
    _transform(center, delta, old > 0 && distance > 0 ? distance / old : 1);
  }

  void _transform(Offset at, Offset delta, double scale) => _navigate(InputSample(
    id: 0, kind: InputKind.touchpad, x: at.dx, y: at.dy, panX: delta.dx, panY: delta.dy, scale: scale,
  ));

  void _release(PointerEvent event) {
    if (!mounted || _done) return;
    if (_touches.remove(event.pointer) != null && _touches.length == 1) {
      _navigate(const InputSample(id: 0, kind: InputKind.touchpadEnd));
    }
    if (event.pointer != _owner) return;
    _owner = null;
    if (event is PointerCancelEvent) return _finish(null);
    final at = event.localPosition;
    if (!_overCanvas(at)) return _finish(null);
    if (_refreshing || _image == null) {
      _pendingPick = at;
    } else {
      _finish(_sample(at));
    }
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (_done || event is KeyUpEvent) return KeyEventResult.handled;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        _finish(null);
      case LogicalKeyboardKey.digit0 when HardwareKeyboard.instance.isControlPressed:
        widget.fitAll();
        _refresh();
      case LogicalKeyboardKey.equal || LogicalKeyboardKey.add || LogicalKeyboardKey.numpadAdd:
        _transform(_point ?? context.size!.center(Offset.zero), Offset.zero, 1.5);
      case LogicalKeyboardKey.minus || LogicalKeyboardKey.numpadSubtract:
        _transform(_point ?? context.size!.center(Offset.zero), Offset.zero, 1 / 1.5);
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final point = _point;
    final color = point == null ? null : _sample(point);
    return Focus(
      focusNode: _focus,
      onFocusChange: (focused) {
        if (!focused && mounted) _finish(null);
      },
      onKeyEvent: _key,
      child: LayoutBuilder(builder: (context, constraints) => Stack(fit: StackFit.expand, children: [
        MouseRegion(
          cursor: SystemMouseCursors.precise,
          onExit: (_) => setState(() => _point = null),
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerHover: _preview,
            onPointerDown: _down,
            onPointerMove: _move,
            onPointerUp: _release,
            onPointerCancel: _release,
            onPointerSignal: (event) {
              if (event is PointerScrollEvent) {
                final at = event.localPosition;
                _navigate(InputSample(id: 0, kind: InputKind.wheel, x: at.dx, y: at.dy, scrollDy: event.scrollDelta.dy));
              }
            },
            onPointerPanZoomStart: (_) => _scale = 1,
            onPointerPanZoomUpdate: (event) {
              final scale = event.scale > 0 ? event.scale : _scale;
              _transform(event.localPosition, event.localPanDelta, scale / _scale);
              _scale = scale;
            },
            onPointerPanZoomEnd: (_) => _navigate(const InputSample(id: 0, kind: InputKind.touchpadEnd)),
            child: _image == null || _refreshing ? null : RawImage(
              image: _image,
              scale: _ratio,
              alignment: Alignment.topLeft,
              filterQuality: FilterQuality.none,
              fit: BoxFit.none,
            ),
          ),
        ),
        if (point != null && color != null)
          Positioned(
            left: (point.dx - 60).clamp(6.0, (constraints.maxWidth - 126).clamp(6.0, double.infinity)),
            top: point.dy >= 212 ? point.dy - 202 : point.dy + 52,
            child: IgnorePointer(child: _lens(t, point, color)),
          ),
        SafeArea(child: Align(alignment: Alignment.bottomCenter, child: Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Material(
            key: _bar,
            color: t.surface,
            shape: StadiumBorder(side: BorderSide(color: t.edge)),
            elevation: 4,
            child: Padding(
              padding: const EdgeInsets.only(left: 20, right: 8),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Flexible(child: Text('Pick from canvas', style: TextStyle(color: t.ink))),
                const SizedBox(width: 16),
                KitAction('Cancel', () => _finish(null), child: Text('Cancel',
                    style: TextStyle(color: t.ink, decoration: TextDecoration.underline))),
              ]),
            ),
          ),
        ))),
      ])),
    );
  }

  Widget _lens(BrandTokens t, Offset point, int color) {
    final hex = (color & 0xffffff).toRadixString(16).padLeft(6, '0').toUpperCase();
    return Material(
      elevation: 4,
      color: t.surface,
      shape: RoundedRectangleBorder(side: BorderSide(color: t.edge), borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(5),
        child: Column(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: CustomPaint(size: const Size.square(110), painter: _Pixels(_image!, point * _ratio)),
          ),
          SizedBox(height: 31, child: Row(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 18, height: 18, decoration: BoxDecoration(
              shape: BoxShape.circle, color: Color(color), border: Border.all(color: t.edge))),
            const SizedBox(width: 7),
            Text('#$hex', style: TextStyle(color: t.ink, fontWeight: FontWeight.bold)),
          ])),
        ]),
      ),
    );
  }
}

class _Pixels extends CustomPainter {
  _Pixels(this.image, this.point);

  final ui.Image image;
  final Offset point;

  @override
  void paint(Canvas canvas, Size size) {
    final source = Rect.fromLTWH(point.dx.floorToDouble() - 5, point.dy.floorToDouble() - 5, 11, 11);
    canvas.drawImageRect(image, source, Offset.zero & size, Paint()..filterQuality = FilterQuality.none);
    final outline = Paint()..style = PaintingStyle.stroke;
    canvas.drawRect(const Rect.fromLTWH(49.5, 49.5, 11, 11), outline);
    canvas.drawRect(const Rect.fromLTWH(50.5, 50.5, 9, 9), outline..color = Colors.white);
  }

  @override
  bool shouldRepaint(_Pixels old) => old.point != point || old.image != image;
}
