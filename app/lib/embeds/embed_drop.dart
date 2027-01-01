import 'dart:async';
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

class CanvasDropRegion extends StatefulWidget {
  const CanvasDropRegion({
    super.key,
    required this.area,
    required this.paletteBounds,
    required this.onDrop,
    this.onText,
    required this.images,
  });

  final bool images;
  final void Function(Offset, String)? onText;
  final Rect area;
  final Rect? Function() paletteBounds;
  final Future<void> Function(Offset, Future<List<ImageInput>> Function())
  onDrop;

  @override
  State<CanvasDropRegion> createState() => _CanvasDropRegionState();
}

class _CanvasDropRegionState extends State<CanvasDropRegion> {
  (Offset, bool)? _hint;

  void _showHint((Offset, bool)? hint) {
    if (mounted && _hint != hint) setState(() => _hint = hint);
  }

  (Offset, bool)? _target(DropSession session, Offset point) {
    if (!widget.area.contains(point) ||
        !session.allowedOperations.contains(DropOperation.copy)) {
      return null;
    }
    if (session.items.any((item) => item.canProvide(Formats.fileUri))) {
      return widget.images ? (point, false) : null;
    }
    return widget.onText != null && session.items.any((item) => item.canProvide(Formats.plainText))
        ? (point, true)
        : null;
  }

  Future<void> _drop(PerformDropEvent event) async {
    _showHint(null);
    if (event.acceptedOperation != DropOperation.copy) return;
    final target = _target(event.session, event.position.local);
    if (target == null) return;
    final (point, text) = target;
    if (!text) return performImageDrop(widget.area, event, widget.onDrop);
    final item = event.session.items.firstWhere(
      (item) => item.canProvide(Formats.plainText),
    );
    final result = Completer<String?>();
    final progress = item.dataReader?.getValue(
      Formats.plainText,
      result.complete,
      onError: (_) => result.complete(null),
    );
    if (progress == null) return;
    final value = await result.future;
    if (mounted && value != null && value.isNotEmpty) {
      widget.onText?.call(point, value);
    }
  }

  late final _region = DropRegion(
    formats: const [Formats.fileUri, Formats.plainText],
    hitTestBehavior: HitTestBehavior.translucent,
    onDropOver: (event) {
      final target = _target(event.session, event.position.local);
      _showHint(target);
      return target == null ? DropOperation.none : DropOperation.copy;
    },
    onDropLeave: (_) => _showHint(null),
    onDropEnded: (_) => _showHint(null),
    onPerformDrop: _drop,
    child: const SizedBox.expand(),
  );

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      _region,
      if (_hint case (final point, final text) when widget.area.contains(point))
        Positioned.fromRect(
          rect: widget.area,
          child: IgnorePointer(
            child: DropHint(
              text: text,
              point: point - widget.area.topLeft,
              palette: widget.paletteBounds()?.shift(-widget.area.topLeft),
            ),
          ),
        ),
    ],
  );
}

class DropHint extends StatelessWidget {
  const DropHint({
    super.key,
    required this.point,
    this.palette,
    this.text = false,
  });

  final bool text;

  final Rect? palette;

  final Offset point;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final selection = BrandTokens.of(context).selection;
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
          Positioned.fill(child: CustomPaint(painter: _DropOutline(selection))),
          Positioned(
            left: point.dx - 7,
            top: point.dy - 7,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selection,
                boxShadow: [
                  const BoxShadow(color: Colors.white, spreadRadius: 1),
                  BoxShadow(
                    color: selection.withValues(alpha: .25),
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
                color: selection,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.add_photo_alternate_outlined,
                    color: Colors.white,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      text ? 'Drop to add text' : 'Drop to add images',
                      style: const TextStyle(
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
  const _DropOutline(this.selection);

  final Color selection;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 20 || size.height <= 20) return;
    final outline = RRect.fromRectAndRadius(
      (Offset.zero & size).deflate(10),
      const Radius.circular(18),
    );
    canvas.drawRRect(
      outline,
      Paint()..color = selection.withValues(alpha: .07),
    );
    final backing = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.5;
    final stroke = Paint()
      ..color = selection
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;
    final path = Path()..addRRect(outline);
    for (final metric in path.computeMetrics()) {
      for (var start = 0.0; start < metric.length; start += 14) {
        final dash = metric.extractPath(start, math.min(start + 8, metric.length));
        canvas.drawPath(dash, backing);
        canvas.drawPath(dash, stroke);
      }
    }
  }

  @override
  bool shouldRepaint(_DropOutline oldDelegate) => oldDelegate.selection != selection;
}
