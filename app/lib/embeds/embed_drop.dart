import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

import '../theme/brand.dart';
import 'add_images.dart';
import 'embed_clipboard.dart';

bool canDropImages(Rect area, DropSession session, Offset point) =>
    area.contains(point) &&
    session.allowedOperations.contains(DropOperation.copy) &&
    session.items.any((item) => item.canProvide(Formats.fileUri));

Future<void> performImageDrop(
  Rect area,
  PerformDropEvent event,
  Future<void> Function(Offset, Future<List<ImageInput>> Function()) add,
) async {
  final point = event.position.local;
  if (event.acceptedOperation != DropOperation.copy ||
      !canDropImages(area, event.session, point)) {
    return;
  }
  await add(
    point,
    () => Future.wait([
      for (final item in event.session.items)
        if (item.dataReader case final reader?) readLocalImagePath(reader),
    ]),
  );
}

class CanvasImageDropRegion extends StatefulWidget {
  const CanvasImageDropRegion({
    super.key,
    required this.area,
    required this.paletteBounds,
    required this.onDrop,
  });

  final Rect area;
  final Rect? Function() paletteBounds;
  final Future<void> Function(Offset, Future<List<ImageInput>> Function())
  onDrop;

  @override
  State<CanvasImageDropRegion> createState() => _CanvasImageDropRegionState();
}

class _CanvasImageDropRegionState extends State<CanvasImageDropRegion> {
  Offset? _hintAt;

  void _showHint(Offset? point) {
    if (mounted && _hintAt != point) setState(() => _hintAt = point);
  }

  // Keep the plugin registration stable while the canvas redraws every frame.
  late final _region = DropRegion(
    formats: const [Formats.fileUri],
    hitTestBehavior: HitTestBehavior.translucent,
    onDropOver: (event) {
      final point = event.position.local;
      final accepted = canDropImages(widget.area, event.session, point);
      _showHint(accepted ? point : null);
      return accepted ? DropOperation.copy : DropOperation.none;
    },
    onDropLeave: (_) => _showHint(null),
    onDropEnded: (_) => _showHint(null),
    onPerformDrop: (event) {
      _showHint(null);
      return performImageDrop(widget.area, event, widget.onDrop);
    },
    child: const SizedBox.expand(),
  );

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      _region,
      if (_hintAt case final point? when widget.area.contains(point))
        Positioned.fromRect(
          rect: widget.area,
          child: IgnorePointer(
            child: DropHint(
              point: point - widget.area.topLeft,
              palette: widget.paletteBounds()?.shift(-widget.area.topLeft),
            ),
          ),
        ),
    ],
  );
}

class DropHint extends StatelessWidget {
  const DropHint({super.key, required this.point, this.palette});

  final Rect? palette;

  final Offset point;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = math.min(constraints.maxWidth, 208.0);
      final left = (point.dx - width / 2).clamp(
        0.0,
        constraints.maxWidth - width,
      );
      var top = math.max(0.0, point.dy - 48);
      if (palette case final bounds?) {
        const labelHeight = 36.0;
        if (bounds.overlaps(Rect.fromLTWH(left, top, width, labelHeight))) {
          final below = math.max(bounds.bottom + 4, point.dy + 44);
          top = below + labelHeight <= constraints.maxHeight
              ? below
              : math.max(0.0, bounds.top - labelHeight - 4);
        }
      }
      return Stack(
        children: [
          const Positioned.fill(child: CustomPaint(painter: _DropOutline())),
          Positioned(
            left: point.dx - 7,
            top: point.dy - 7,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selectionColor,
                boxShadow: [
                  BoxShadow(
                    color: selectionColor.withValues(alpha: .25),
                    spreadRadius: 6,
                  ),
                ],
              ),
              child: const SizedBox.square(dimension: 14),
            ),
          ),
          Positioned(
            left: left.toDouble(),
            top: top,
            width: width,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                color: selectionColor,
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.add_photo_alternate_outlined,
                    color: Colors.white,
                    size: 18,
                  ),
                  SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Drop to add images',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    },
  );
}

class _DropOutline extends CustomPainter {
  const _DropOutline();

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 20 || size.height <= 20) return;
    final outline = RRect.fromRectAndRadius(
      (Offset.zero & size).deflate(10),
      const Radius.circular(18),
    );
    canvas.drawRRect(
      outline,
      Paint()..color = selectionColor.withValues(alpha: .07),
    );
    final stroke = Paint()
      ..color = selectionColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;
    final path = Path()..addRRect(outline);
    for (final metric in path.computeMetrics()) {
      for (var start = 0.0; start < metric.length; start += 14) {
        canvas.drawPath(
          metric.extractPath(start, math.min(start + 8, metric.length)),
          stroke,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DropOutline oldDelegate) => false;
}
