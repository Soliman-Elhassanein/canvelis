import 'package:flutter/material.dart';

import '../theme/brand.dart';

class CopyArea extends StatefulWidget {
  const CopyArea({super.key, required this.cancel, required this.copy});

  final VoidCallback cancel;
  final ValueChanged<Rect> copy;

  @override
  State<CopyArea> createState() => _CopyAreaState();
}

class _CopyAreaState extends State<CopyArea> {
  final _bounds = ValueNotifier<Rect?>(null);
  int? _pointer;
  late Offset _start;
  bool _released = false;

  @override
  void dispose() {
    _pointer = null;
    _bounds.dispose();
    super.dispose();
  }

  Rect _area(Offset end) => Rect.fromPoints(_start, end).intersect(Offset.zero & context.size!);

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Stack(fit: StackFit.expand, children: [
      MouseRegion(
        cursor: SystemMouseCursors.precise,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            if (_released || _pointer != null || event.buttons != 1) return;
            _pointer = event.pointer;
            _start = event.localPosition;
          },
          onPointerMove: (event) {
            if (event.pointer == _pointer) _bounds.value = _area(event.localPosition);
          },
          onPointerCancel: (event) {
            if (event.pointer == _pointer) widget.cancel();
          },
          onPointerUp: (event) {
            if (event.pointer != _pointer) return;
            _pointer = null;
            _released = true;
            _bounds.value = null;
            final area = _area(event.localPosition);
            if (area.isEmpty) return widget.cancel();
            widget.copy(area);
          },
          child: RepaintBoundary(child: CustomPaint(painter: _Outline(_bounds, t.night, t.selection))),
        ),
      ),
      SafeArea(child: Align(alignment: Alignment.topCenter, child: Padding(
        padding: const EdgeInsets.only(top: 72),
        child: Material(
          color: t.surface,
          shape: StadiumBorder(side: BorderSide(color: t.line)),
          elevation: 3,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const SizedBox(width: 14),
            Icon(Icons.crop, color: t.ink, size: 22),
            const SizedBox(width: 12),
            Flexible(child: Text('Drag to screenshot', style: TextStyle(color: t.ink, fontWeight: FontWeight.w600))),
            TextButton(onPressed: widget.cancel, child: const Text('Cancel')),
          ]),
        ),
      ))),
    ]);
  }
}

class _Outline extends CustomPainter {
  _Outline(this.bounds, this.shade, this.stroke) : super(repaint: bounds);

  final ValueNotifier<Rect?> bounds;
  final Color shade;
  final Color stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final area = bounds.value;
    if (area == null || area.isEmpty) return;
    canvas.drawPath(Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRect(area), Paint()..color = shade.withAlpha(68));
    canvas.drawRect(area, Paint()
      ..color = stroke
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke);
  }

  @override
  bool shouldRepaint(_Outline oldDelegate) => stroke != oldDelegate.stroke || shade != oldDelegate.shade || bounds != oldDelegate.bounds;
}
