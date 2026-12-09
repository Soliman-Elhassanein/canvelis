import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../settings.dart';
import '../src/rust/api.dart' as core;
import '../theme/brand.dart';

/// The drawing tools as a dock of pen tips. Pen and Highlighter tips show their current color; the
/// active tool sits higher than the rest with a pen-tip red dot under it. Holding the active Pen or
/// Highlighter for 400 ms asks for the ink ring through [onHoldTool].
class CanvasDock extends StatelessWidget {
  const CanvasDock({
    super.key,
    required this.position,
    required this.selectedTool,
    required this.canUndo,
    required this.canRedo,
    required this.onSelectTool,
    required this.onUndo,
    required this.onRedo,
    required this.pen,
    required this.highlighter,
    this.onHoldTool,
    this.selectMode = core.SelectMode.lasso,
    this.dockKey,
  });

  final ToolPosition position;
  final core.Tool selectedTool;
  final (int, double) pen;
  final (int, double) highlighter;
  final core.SelectMode selectMode;
  final bool canUndo;
  final bool canRedo;
  final ValueChanged<core.Tool> onSelectTool;
  final VoidCallback? onUndo;
  final VoidCallback? onRedo;

  /// Called with the tool and the tip's center in global coordinates after a 400 ms hold.
  final void Function(core.Tool tool, Offset globalCenter)? onHoldTool;
  final Key? dockKey;

  static const holdDuration = Duration(milliseconds: 400);
  static const lift = 8.0;

  bool get _vertical => position == ToolPosition.left || position == ToolPosition.right;

  /// Quarter turns that point a tip toward the canvas from this edge.
  int get _turns => switch (position) {
    ToolPosition.bottom => 0,
    ToolPosition.left => 1,
    ToolPosition.top => 2,
    ToolPosition.right => 3,
  };

  Offset get _liftOffset => switch (position) {
    ToolPosition.bottom => const Offset(0, -lift),
    ToolPosition.top => const Offset(0, lift),
    ToolPosition.left => const Offset(lift, 0),
    ToolPosition.right => const Offset(-lift, 0),
  };

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    String px(double w) => w == w.roundToDouble() ? w.toStringAsFixed(0) : w.toStringAsFixed(1);
    final tools = <(core.Tool, PenTipKind, String, String, int?)>[
      (core.Tool.draw, PenTipKind.pen, 'Pen',
        'Pen, ${DrawingPresets.pen.colorName(pen.$1)}, ${px(pen.$2)} px', pen.$1),
      (core.Tool.highlight, PenTipKind.highlighter, 'Highlighter',
        'Highlighter, ${DrawingPresets.highlighter.colorName(highlighter.$1)}, ${px(highlighter.$2)} px', highlighter.$1),
      (core.Tool.erasePart, PenTipKind.erasePart, 'Erase part', 'Erase part', null),
      (core.Tool.eraseStroke, PenTipKind.eraseStroke, 'Erase stroke', 'Erase stroke', null),
      (core.Tool.select, selectMode == core.SelectMode.lasso ? PenTipKind.lasso : PenTipKind.rectangle, 'Select',
        'Select, ${selectMode.name}, tap again to choose lasso or rectangle', null),
    ];
    final items = <Widget>[
      for (final (tool, kind, tooltip, label, color) in tools)
        _DockTip(
          key: ValueKey('dock-tip-${tool.name}'),
          kind: kind,
          color: color,
          active: tool == selectedTool,
          turns: _turns,
          liftOffset: _liftOffset,
          tooltip: tooltip,
          semanticLabel: tool == selectedTool && color != null
              ? '$label, tap again for color and size, hold for the ink ring'
              : label,
          onTap: () => onSelectTool(tool),
          onHold: color != null && tool == selectedTool && onHoldTool != null
              ? (center) => onHoldTool!(tool, center)
              : null,
        ),
      _vertical
          ? SizedBox(width: 30, child: Divider(height: 10, color: t.line))
          : SizedBox(height: 30, child: VerticalDivider(width: 10, color: t.line)),
      _DockButton(icon: Icons.undo, tooltip: 'Undo', enabled: canUndo, onPressed: onUndo),
      _DockButton(icon: Icons.redo, tooltip: 'Redo', enabled: canRedo, onPressed: onRedo),
    ];
    return Material(
      key: dockKey,
      color: t.surface.withValues(alpha: 0.97),
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shadowColor: Colors.black.withValues(alpha: 0.35),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: t.line),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: _vertical ? 2 : 8, vertical: _vertical ? 8 : 2),
        child: _vertical
            ? SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: items))
            : SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(mainAxisSize: MainAxisSize.min, children: items),
              ),
      ),
    );
  }
}

enum PenTipKind { pen, highlighter, erasePart, eraseStroke, lasso, rectangle }

class _DockTip extends StatelessWidget {
  const _DockTip({
    super.key,
    required this.kind,
    required this.color,
    required this.active,
    required this.turns,
    required this.liftOffset,
    required this.tooltip,
    required this.semanticLabel,
    required this.onTap,
    this.onHold,
  });

  final PenTipKind kind;
  final int? color;
  final bool active;
  final int turns;
  final Offset liftOffset;
  final String tooltip;
  final String semanticLabel;
  final VoidCallback onTap;
  final void Function(Offset globalCenter)? onHold;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final tip = SizedBox(
      width: 44,
      height: 52,
      child: Stack(alignment: Alignment.center, children: [
        AnimatedSlide(
          offset: active ? Offset(liftOffset.dx / 44, liftOffset.dy / 52) : Offset.zero,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          child: RotatedBox(
            quarterTurns: turns,
            child: CustomPaint(
              size: const Size(24, 46),
              painter: PenTipPainter(kind: kind, color: color, tokens: t),
            ),
          ),
        ),
        if (active)
          Align(
            alignment: switch (turns) {
              1 => Alignment.centerLeft,
              2 => Alignment.topCenter,
              3 => Alignment.centerRight,
              _ => Alignment.bottomCenter,
            },
            child: Container(
              width: 5,
              height: 5,
              margin: const EdgeInsets.all(1),
              decoration: BoxDecoration(color: t.penTip, shape: BoxShape.circle),
            ),
          ),
      ]),
    );
    return Semantics(
      button: true,
      selected: active,
      label: semanticLabel,
      excludeSemantics: true,
      child: Tooltip(
        message: tooltip,
        triggerMode: onHold == null ? TooltipTriggerMode.longPress : TooltipTriggerMode.manual,
        child: RawGestureDetector(
          gestures: {
            TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              TapGestureRecognizer.new,
              (r) => r.onTap = onTap,
            ),
            if (onHold != null)
              LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(duration: CanvasDock.holdDuration),
                (r) => r.onLongPress = () {
                  final box = context.findRenderObject() as RenderBox?;
                  if (box == null || !box.hasSize) return;
                  onHold!(box.localToGlobal(box.size.center(Offset.zero)));
                },
              ),
          },
          child: MouseRegion(cursor: SystemMouseCursors.click, child: tip),
        ),
      ),
    );
  }
}

class _DockButton extends StatelessWidget {
  const _DockButton({required this.icon, required this.tooltip, required this.enabled, this.onPressed});

  final IconData icon;
  final String tooltip;
  final bool enabled;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return IconButton(
      style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48)),
      icon: Icon(icon, color: enabled ? t.ink : t.graphite.withValues(alpha: 0.5), semanticLabel: tooltip),
      tooltip: tooltip,
      onPressed: enabled ? onPressed : null,
    );
  }
}

/// Draws one tool as a pen seen from the side, tip up, in a 26 × 50 box.
class PenTipPainter extends CustomPainter {
  const PenTipPainter({required this.kind, required this.tokens, this.color});

  final PenTipKind kind;
  final int? color;
  final BrandTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 26, size.height / 50);
    final body = Paint()..color = tokens.desk;
    final edge = Paint()
      ..color = tokens.line
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final ink = Paint()..color = tokens.ink;
    switch (kind) {
      case PenTipKind.pen:
        final nib = Path()
          ..moveTo(6, 22)
          ..lineTo(13, 4)
          ..lineTo(20, 22)
          ..close();
        canvas.drawRect(const Rect.fromLTWH(6, 22, 14, 28), ink);
        canvas.drawPath(nib, body);
        canvas.drawPath(nib, edge);
        canvas.drawPath(
          Path()
            ..moveTo(10.5, 10.5)
            ..lineTo(13, 4)
            ..lineTo(15.5, 10.5)
            ..close(),
          Paint()..color = color != null ? Color(color!) : tokens.ink,
        );
      case PenTipKind.highlighter:
        canvas.drawRRect(RRect.fromLTRBR(5, 20, 21, 50, const Radius.circular(2)), body);
        canvas.drawRRect(RRect.fromLTRBR(5, 20, 21, 50, const Radius.circular(2)), edge);
        canvas.drawPath(
          Path()
            ..moveTo(6, 20)
            ..lineTo(9, 10)
            ..lineTo(17, 10)
            ..lineTo(20, 20)
            ..close(),
          body,
        );
        canvas.drawRect(const Rect.fromLTWH(9, 3, 8, 8), Paint()..color = color != null ? Color(color!) : tokens.ink);
      case PenTipKind.erasePart || PenTipKind.eraseStroke:
        canvas.drawRRect(RRect.fromLTRBR(5, 18, 21, 50, const Radius.circular(2)), body);
        canvas.drawRRect(RRect.fromLTRBR(5, 18, 21, 50, const Radius.circular(2)), edge);
        canvas.drawRRect(RRect.fromLTRBR(5, 6, 21, 19, const Radius.circular(3)), Paint()..color = tokens.danger.withValues(alpha: 0.45));
        if (kind == PenTipKind.eraseStroke) {
          canvas.drawLine(const Offset(8, 30), const Offset(18, 30), ink..strokeWidth = 2);
          canvas.drawLine(const Offset(8, 36), const Offset(18, 36), ink..strokeWidth = 2);
        }
      case PenTipKind.lasso || PenTipKind.rectangle:
        canvas.drawRRect(RRect.fromLTRBR(5, 22, 21, 50, const Radius.circular(2)), body);
        canvas.drawRRect(RRect.fromLTRBR(5, 22, 21, 50, const Radius.circular(2)), edge);
        final outline = Paint()
          ..color = tokens.ink
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6;
        final path = kind == PenTipKind.lasso
            ? (Path()..addOval(const Rect.fromLTWH(4, 5, 18, 12)))
            : (Path()..addRect(const Rect.fromLTWH(5, 5, 16, 12)));
        for (final metric in path.computeMetrics()) {
          for (var d = 0.0; d < metric.length; d += 5.5) {
            canvas.drawPath(metric.extractPath(d, d + 3), outline);
          }
        }
    }
  }

  @override
  bool shouldRepaint(PenTipPainter old) => old.kind != kind || old.color != color || old.tokens != tokens;
}
