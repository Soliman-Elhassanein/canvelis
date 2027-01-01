import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/brand.dart' show swatchInk;

Offset clearShift(Rect box, Rect area, List<Rect> panels) {
  final safe = Rect.fromLTRB(area.left + 10, area.top + 62, area.right - 10, area.bottom - 10);
  final left = box.width > safe.width ? safe.left : box.left.clamp(safe.left, safe.right - box.width).toDouble();
  final top = box.height > safe.height ? safe.top : box.top.clamp(safe.top, safe.bottom - box.height).toDouble();
  final nearest = Offset(left, top) - box.topLeft;
  Offset? best;
  for (final x in [left, for (final panel in panels) ...[panel.left - box.width - 1, panel.right + 1]]) {
    for (final y in [top, for (final panel in panels) ...[panel.top - box.height - 1, panel.bottom + 1]]) {
      final moved = Offset(x, y) & box.size;
      final shift = moved.topLeft - box.topLeft;
      if (x < safe.left || y < safe.top || moved.right > safe.right || moved.bottom > safe.bottom) continue;
      if (panels.any(moved.overlaps) || best != null && best.distance <= shift.distance) continue;
      best = shift;
    }
  }
  return best ?? nearest;
}

class MapControl extends StatelessWidget {
  const MapControl(this.label, this.color, {this.icon, this.count, this.cursor = SystemMouseCursors.click, super.key});

  static const target = 44.0;
  static const face = 26.0;

  final String label;
  final Color color;
  final IconData? icon;
  final int? count;
  final MouseCursor cursor;

  static Rect faceAt(Offset center) => Rect.fromCenter(center: center, width: face, height: face);

  static Offset clear(Offset wanted, Rect topic, Rect area, List<Rect> panels) {
    final room = area.deflate(face / 2);
    final blocked = [for (final panel in panels) panel.inflate(face / 2)];
    bool free(Offset at) => room.contains(at) && !blocked.any((panel) => panel.contains(at));
    if (free(wanted)) return wanted;
    for (final gap in const [5.0, face, face * 2]) {
      final edge = topic.inflate(gap);
      Offset? best;
      for (final (from, to) in [
        (edge.topLeft, edge.topRight),
        (edge.topRight, edge.bottomRight),
        (edge.bottomRight, edge.bottomLeft),
        (edge.bottomLeft, edge.topLeft),
      ]) {
        final steps = ((to - from).distance / 6).ceil();
        for (var i = 0; i < steps; i++) {
          final at = Offset.lerp(from, to, i / steps)!;
          if (free(at) && (best == null || (at - wanted).distance < (best - wanted).distance)) best = at;
        }
      }
      if (best != null) return best;
    }
    return wanted;
  }

  static Widget at(Offset center, {required Offset topic, required Widget child}) {
    final away = topic - center;
    final size = (2 * math.max(away.dx.abs(), away.dy.abs()) - 12).clamp(face, target).toDouble();
    return Positioned.fromRect(
      rect: Rect.fromCenter(center: center, width: size, height: size),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final ink = swatchInk(color);
    return Semantics(
      button: true,
      label: count == null ? label : '$label, $count hidden',
      excludeSemantics: true,
      child: Tooltip(
        message: label,
        child: MouseRegion(
          cursor: cursor,
          child: Center(
            child: Container(
              height: face,
              constraints: const BoxConstraints(minWidth: face),
              padding: EdgeInsets.symmetric(horizontal: count == null ? 0 : 5),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(face / 2),
                border: Border.all(color: Colors.white, width: 2),
              ),
              child: count == null
                  ? Icon(icon, size: 18, color: ink)
                  : Center(
                      widthFactor: 1,
                      child: Text(
                        '$count',
                        textScaler: TextScaler.noScaling,
                        style: TextStyle(color: ink, fontSize: 12, height: 1, fontWeight: FontWeight.w700),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
