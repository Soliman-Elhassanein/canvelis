import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';

class CanvasPicker extends StatefulWidget {
  const CanvasPicker({super.key, required this.boundary, required this.unreadable, required this.finish, required this.failed});

  final GlobalKey boundary;
  final List<Rect>? Function()? unreadable;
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
  List<Rect> _blocked = const [];
  late double _ratio;
  int? _owner;
  Offset? _point;
  bool _done = false;
  late final Timer _deadline;

  @override
  void initState() {
    super.initState();
    _deadline = Timer(const Duration(milliseconds: 1500), _fail);
    _focus.requestFocus();
    _prepare();
  }

  @override
  void didUpdateWidget(CanvasPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.unreadable == null) _prepare();
  }

  void _prepare() {
    if (widget.unreadable != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _capture());
    }
  }

  Future<void> _capture() async {
    if (!mounted || _done) return;
    ui.Image? image;
    try {
      final boundary = widget.boundary.currentContext?.findRenderObject();
      final blocked = widget.unreadable!();
      if (blocked == null) return _prepare();
      if (boundary is! RenderRepaintBoundary) return _fail();
      _blocked = blocked;
      _ratio = MediaQuery.devicePixelRatioOf(context);
      image = await boundary.toImage(pixelRatio: _ratio);
      if (!mounted || _done) return;
      final bytes = await image.toByteData();
      if (!mounted || _done) return;
      if (bytes == null) return _fail();
      _deadline.cancel();
      setState(() {
        _image = image;
        _pixels = bytes;
      });
      image = null;
    } catch (_) {
      if (mounted) _fail();
    } finally {
      image?.dispose();
    }
  }

  void _fail() => _finish(null, failed: true);

  void _finish(int? color, {bool failed = false}) {
    if (_done) return;
    _done = true;
    _deadline.cancel();
    if (failed) {
      widget.failed();
    } else {
      widget.finish(color);
    }
  }

  @override
  void dispose() {
    _deadline.cancel();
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
    if (image == null || _blocked.any((rect) => rect.contains(at)) || !_overCanvas(at)) return null;
    final x = (at.dx * _ratio).floor();
    final y = (at.dy * _ratio).floor();
    if (x < 0 || y < 0 || x >= image.width || y >= image.height) return null;
    final rgba = _pixels!.getUint32((y * image.width + x) * 4);
    return (rgba & 255) == 255 ? 0xff000000 | (rgba >> 8) : null;
  }

  void _preview(PointerEvent event) {
    if (_owner != null && event.pointer != _owner) return;
    setState(() => _point = event.localPosition);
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
      onKeyEvent: (_, event) {
        if (event.logicalKey == LogicalKeyboardKey.escape) _finish(null);
        return KeyEventResult.handled;
      },
      child: LayoutBuilder(builder: (context, constraints) => Stack(fit: StackFit.expand, children: [
        MouseRegion(
          cursor: SystemMouseCursors.precise,
          onExit: (_) => setState(() => _point = null),
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerHover: _preview,
            onPointerDown: (event) {
              if (_owner != null || event.buttons != kPrimaryButton) return;
              _owner = event.pointer;
              _preview(event);
            },
            onPointerMove: (event) {
              if (event.pointer == _owner) _preview(event);
            },
            onPointerUp: (event) {
              if (event.pointer != _owner) return;
              _owner = null;
              if (_image == null) return;
              final at = event.localPosition;
              final color = _sample(at);
              _finish(color, failed: color == null && _overCanvas(at));
            },
            onPointerCancel: (event) {
              if (event.pointer == _owner) _finish(null);
            },
            child: _image == null ? null : RawImage(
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
            shape: StadiumBorder(side: BorderSide(color: t.line)),
            elevation: 4,
            child: Padding(
              padding: const EdgeInsets.only(left: 20, right: 8),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Flexible(child: Text('Pick from canvas', style: TextStyle(color: t.ink))),
                const SizedBox(width: 16),
                TextButton(onPressed: () => _finish(null), child: Text('Cancel',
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
      shape: RoundedRectangleBorder(side: BorderSide(color: t.line), borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(5),
        child: Column(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: CustomPaint(size: const Size.square(110), painter: _Pixels(_image!, point * _ratio)),
          ),
          SizedBox(height: 31, child: Row(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 18, height: 18, decoration: BoxDecoration(
              shape: BoxShape.circle, color: Color(color), border: Border.all(color: t.line))),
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
