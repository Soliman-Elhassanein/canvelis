import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../settings.dart';
import '../src/rust/api.dart' show SelectMode, ShapeKind, Tool;
import '../theme/brand.dart';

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
    this.penKind = PenKind.fountain,
    required this.highlighter,
    required this.handSelected,
    required this.handKeys,
    required this.onSelectHand,
    this.laserSelected = false,
    this.onSelectLaser,
    this.onHoldTool,
    this.selectMode = SelectMode.lasso,
    this.shapeKind = ShapeKind.rectangle,
    this.eraserMode = EraserMode.part,
    this.onMoreOptions,
    this.moreOptionsOpen = false,
    this.moreOptionsAnchorKey,
    this.dockKey,
  });

  final ToolPosition position;
  final Tool selectedTool;
  final bool handSelected;
  final String handKeys;
  TextSpan get handTooltip => TextSpan(text: handKeys.isEmpty ? 'Hand' : 'Hand ($handKeys)', semanticsLabel: 'Hand');
  final VoidCallback onSelectHand;
  final bool laserSelected;
  final VoidCallback? onSelectLaser;
  final (int, double) pen;
  final PenKind penKind;
  final (int, double) highlighter;
  final SelectMode selectMode;
  final ShapeKind shapeKind;
  final EraserMode eraserMode;
  final bool canUndo;
  final bool canRedo;
  final ValueChanged<Tool> onSelectTool;
  final VoidCallback? onUndo;
  final VoidCallback? onRedo;

  final ValueChanged<Tool>? onHoldTool;
  final VoidCallback? onMoreOptions;
  final bool moreOptionsOpen;
  final Key? moreOptionsAnchorKey;
  final Key? dockKey;

  static const holdDuration = Duration(milliseconds: 400);
  static const _tipSize = 44.0;
  static const length = 11 * _tipSize + 10 + 2 * 6;

  bool get _vertical => position == ToolPosition.left || position == ToolPosition.right;

  int get turns => switch (position) {
    ToolPosition.bottom => 0,
    ToolPosition.left => 1,
    ToolPosition.top => 2,
    ToolPosition.right => 3,
  };

  List<(Tool?, DockToolKind, String, String, Color, bool)> tools(BrandTokens t) {
    final neutral = t.selected;
    final laserActive = !handSelected && laserSelected && onSelectLaser != null;
    final toolActive = !handSelected && !laserActive;
    String px(double w) => w == w.roundToDouble() ? w.toStringAsFixed(0) : w.toStringAsFixed(1);
    final erasing = selectedTool == Tool.erasePart || selectedTool == Tool.eraseStroke;
    final eraserLabel = eraserMode == EraserMode.part ? 'erase part' : 'erase stroke';
    return [
      (Tool.draw, switch (penKind) {
        PenKind.fountain => DockToolKind.pen,
        PenKind.ballpoint => DockToolKind.ballpoint,
        PenKind.dashed => DockToolKind.dashed,
      }, 'Pen',
        'Pen, ${DrawingPresets.pen.colorName(pen.$1)}, ${px(pen.$2)} px', Color(pen.$1).withValues(alpha: 1),
        toolActive && selectedTool == Tool.draw),
      (Tool.highlight, DockToolKind.highlighter, 'Highlighter',
        'Highlighter, ${DrawingPresets.highlighter.colorName(highlighter.$1)}, ${px(highlighter.$2)} px',
        Color(highlighter.$1).withValues(alpha: 1), toolActive && selectedTool == Tool.highlight),
      if (onSelectLaser != null) (null, DockToolKind.laser, 'Laser', 'Laser', neutral, laserActive),
      (Tool.shape, switch (shapeKind) {
        ShapeKind.line => DockToolKind.line,
        ShapeKind.arrow => DockToolKind.arrow,
        ShapeKind.rectangle => DockToolKind.box,
        ShapeKind.ellipse => DockToolKind.ellipse,
      }, 'Shapes', 'Shapes, ${shapeKind.name}, tap again to choose line, arrow, rectangle or ellipse', neutral,
        toolActive && selectedTool == Tool.shape),
      (eraserMode.tool, eraserMode == EraserMode.part ? DockToolKind.erasePart : DockToolKind.eraseStroke, 'Eraser',
        'Eraser, $eraserLabel, tap again to choose part or whole stroke', neutral, toolActive && erasing),
      (Tool.select, selectMode == SelectMode.lasso ? DockToolKind.lasso : DockToolKind.rectangle, 'Select',
        'Select, ${selectMode.name}, tap again to choose lasso or rectangle', neutral, toolActive && selectedTool == Tool.select),
      (Tool.text, DockToolKind.text, 'Text', 'Text, tap to choose text box or page', neutral, toolActive && selectedTool == Tool.text),
      (null, DockToolKind.hand, 'Hand', 'Hand', neutral, handSelected),
    ];
  }

  VoidCallback actionFor(Tool? tool, DockToolKind kind) {
    if (tool != null) return () => onSelectTool(tool);
    return kind == DockToolKind.laser ? onSelectLaser! : onSelectHand;
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final entries = tools(t);
    final tips = <_DockTip>[
      for (final (tool, kind, tooltip, label, _, active) in entries)
        _DockTip(
          key: ValueKey('dock-tip-${kind == DockToolKind.erasePart || kind == DockToolKind.eraseStroke ? 'erase' : tool?.name ?? kind.name}'),
          kind: kind,
          active: active,
          tooltip: tooltip,
          richTooltip: kind == DockToolKind.hand ? handTooltip : null,
          semanticLabel: active && (tool == Tool.draw || tool == Tool.highlight)
              ? '$label, tap again for color and size, or hold to open menu'
              : label,
          onTap: actionFor(tool, kind),
          onHold: tool != null && (tool == Tool.draw || tool == Tool.highlight) && onHoldTool != null
              ? () => onHoldTool!(tool)
              : null,
        ),
    ];
    final actions = <Widget>[
      _vertical
          ? SizedBox(width: 30, child: Divider(height: 10, color: t.line))
          : SizedBox(height: 30, child: VerticalDivider(width: 10, color: t.line)),
      _DockButton(icon: Icons.undo, tooltip: 'Undo', enabled: canUndo, onPressed: onUndo),
      _DockButton(icon: Icons.redo, tooltip: 'Redo', enabled: canRedo, onPressed: onRedo),
      if (onMoreOptions != null)
        KeyedSubtree(
          key: moreOptionsAnchorKey,
          child: _DockButton(
            key: const ValueKey('dock-more-options'),
            icon: _vertical ? Icons.more_vert : Icons.more_horiz,
            tooltip: 'More options',
            enabled: true,
            selected: moreOptionsOpen,
            onPressed: onMoreOptions,
          ),
        ),
    ];
    return Material(
      key: dockKey,
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 4,
      shadowColor: t.shadow.withValues(alpha: 0.22),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: t.line),
      ),
      child: _DockStrip(vertical: _vertical, tips: tips, actions: actions),
    );
  }
}

class _DockStrip extends StatefulWidget {
  const _DockStrip({required this.vertical, required this.tips, required this.actions});

  final bool vertical;
  final List<_DockTip> tips;
  final List<Widget> actions;

  int get selected => tips.indexWhere((tip) => tip.active);

  @override
  State<_DockStrip> createState() => _DockStripState();
}

class _DockStripState extends State<_DockStrip> {
  final _scroll = ScrollController(keepScrollOffset: false);
  bool _before = false;
  bool _after = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_DockStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected != oldWidget.selected) _revealSelected();
  }

  void _revealSelected() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.selected >= 0) _reveal(widget.selected);
    });
  }

  void _reveal(int index) {
    final position = _scroll.position;
    const side = CanvasDock._tipSize;
    final start = index * side;
    final end = start + side - position.viewportDimension;
    final target = position.pixels.clamp(math.min(start, end), start).toDouble();
    if (target == position.pixels) {
      if (position.isScrollingNotifier.value) position.jumpTo(target);
    } else if (MediaQuery.disableAnimationsOf(context)) {
      position.jumpTo(target);
    } else {
      position.animateTo(target, duration: const Duration(milliseconds: 160), curve: Curves.easeOutCubic);
    }
  }

  void _edges(ScrollMetrics metrics) {
    final before = metrics.extentBefore > 0;
    final after = metrics.extentAfter > 0;
    if (_before == before && _after == after) return;
    setState(() {
      _before = before;
      _after = after;
    });
  }

  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final delta = event.scrollDelta;
      _scroll.position.pointerScroll(delta.dy != 0 ? delta.dy : delta.dx);
    });
  }

  Widget _fade(AlignmentGeometry edge) {
    final color = BrandTokens.of(context).surface;
    return Align(
      alignment: edge,
      child: DecoratedBox(
        decoration: BoxDecoration(gradient: LinearGradient(
          begin: edge,
          end: -edge,
          colors: [color, color.withValues(alpha: 0)],
        )),
        child: SizedBox(width: widget.vertical ? double.infinity : 18, height: widget.vertical ? 18 : double.infinity),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final vertical = widget.vertical;
    final axis = vertical ? Axis.vertical : Axis.horizontal;
    final behavior = ScrollConfiguration.of(context);
    final tools = NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        _edges(notification.metrics);
        _revealSelected();
        return false;
      },
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: (notification) {
          _edges(notification.metrics);
          return false;
        },
        child: ScrollConfiguration(
          behavior: behavior.copyWith(
            scrollbars: false,
            dragDevices: {...behavior.dragDevices, PointerDeviceKind.mouse},
          ),
          child: SingleChildScrollView(
            controller: _scroll,
            scrollDirection: axis,
            child: Flex(direction: axis, mainAxisSize: MainAxisSize.min, children: [
              for (final (i, tip) in widget.tips.indexed)
                FocusableActionDetector(
                  onFocusChange: (focused) {
                    if (focused) _reveal(i);
                  },
                  actions: {
                    ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
                      tip.onTap();
                      return null;
                    }),
                  },
                  child: FocusRing(child: tip),
                ),
            ]),
          ),
        ),
      ),
    );
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerSignal: _wheel,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: vertical ? 2 : 6, vertical: vertical ? 6 : 2),
        child: Flex(direction: axis, mainAxisSize: MainAxisSize.min, children: [
          Flexible(child: Stack(children: [
            tools,
            if (_before || _after)
              Positioned.fill(child: IgnorePointer(child: Stack(children: [
                if (_before) _fade(vertical ? Alignment.topCenter : AlignmentDirectional.centerStart),
                if (_after) _fade(vertical ? Alignment.bottomCenter : AlignmentDirectional.centerEnd),
              ]))),
          ])),
          ...widget.actions,
        ]),
      ),
    );
  }
}

enum DockToolKind {
  pen, ballpoint, dashed, highlighter, laser, erasePart, eraseStroke, lasso, rectangle, line, arrow, box, ellipse, text, hand;

  bool get upright => this == text || this == hand || this == laser;
}

class _DockTip extends StatelessWidget {
  const _DockTip({
    super.key,
    required this.kind,
    required this.active,
    required this.tooltip,
    required this.semanticLabel,
    this.richTooltip,
    required this.onTap,
    this.onHold,
  });

  final DockToolKind kind;
  final bool active;
  final String tooltip;
  final TextSpan? richTooltip;
  final String semanticLabel;
  final VoidCallback onTap;
  final VoidCallback? onHold;

  @override
  Widget build(BuildContext context) {
    void activate() {
      if (active) context.findAncestorStateOfType<_DockStripState>()!._revealSelected();
      onTap();
    }

    final tip = _DockFace(kind: kind, active: active);
    return Semantics(
      button: true,
      selected: active,
      onTap: activate,
      onLongPress: onHold,
      label: semanticLabel,
      excludeSemantics: true,
      child: Tooltip(
        message: richTooltip == null ? tooltip : null,
        richMessage: richTooltip,
        triggerMode: onHold == null ? TooltipTriggerMode.longPress : TooltipTriggerMode.manual,
        child: RawGestureDetector(
          gestures: {
            TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              TapGestureRecognizer.new,
              (r) => r.onTap = activate,
            ),
            if (onHold != null)
              LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(duration: CanvasDock.holdDuration),
                (r) => r.onLongPress = onHold,
              ),
          },
          child: MouseRegion(cursor: SystemMouseCursors.click, child: tip),
        ),
      ),
    );
  }
}

class _DockFace extends StatefulWidget {
  const _DockFace({required this.kind, required this.active});

  final DockToolKind kind;
  final bool active;

  @override
  State<_DockFace> createState() => _DockFaceState();
}

class _DockFaceState extends State<_DockFace> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final color = widget.active ? t.actionFill : t.ink;
    final hint = widget.kind != DockToolKind.hand && (widget.active || _hover);
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: SizedBox.square(
        dimension: CanvasDock._tipSize,
        child: Stack(alignment: Alignment.center, children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            width: 38, height: 38,
            decoration: BoxDecoration(
              color: widget.active ? t.selected : _hover ? t.hover : t.selected.withValues(alpha: 0),
              borderRadius: BorderRadius.circular(11),
            ),
          ),
          Transform.translate(offset: Offset(0, hint ? -2 : 0), child: CustomPaint(
            size: const Size.square(21), painter: _ToolIcon(widget.kind, color),
          )),
          if (hint) Positioned(bottom: 6, child: Container(
            width: 12, height: 2, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(1)),
          )),
        ]),
      ),
    );
  }
}

class _DockButton extends StatelessWidget {
  const _DockButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.enabled,
    this.selected = false,
    this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final bool enabled;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return IconButton(
      style: IconButton.styleFrom(
        minimumSize: const Size.square(CanvasDock._tipSize),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        iconSize: 21,
        padding: EdgeInsets.zero,
      ),
      isSelected: selected,
      icon: Icon(icon, color: enabled ? null : t.graphite.withValues(alpha: 0.5), semanticLabel: tooltip),
      tooltip: tooltip,
      onPressed: enabled ? onPressed : null,
    );
  }
}

class _ToolIcon extends CustomPainter {
  const _ToolIcon(this.kind, this.color);

  final DockToolKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    final path = Path();
    switch (kind) {
      case DockToolKind.pen || DockToolKind.ballpoint || DockToolKind.dashed:
        path..moveTo(3, 21)..lineTo(5, 15)..lineTo(17, 3)..quadraticBezierTo(18, 2, 19, 3)
          ..lineTo(21, 5)..quadraticBezierTo(22, 6, 21, 7)..lineTo(9, 19)..close()
          ..moveTo(14, 6)..lineTo(18, 10);
        if (kind == DockToolKind.pen) path..moveTo(5, 15)..lineTo(9, 19);
        if (kind == DockToolKind.dashed) path..moveTo(12, 21)..lineTo(15, 21)..moveTo(19, 21)..lineTo(22, 21);
      case DockToolKind.highlighter:
        path..moveTo(3, 20)..lineTo(7, 16)..moveTo(5, 14)..lineTo(10, 19)..lineTo(22, 7)
          ..lineTo(17, 2)..close()..moveTo(2, 22)..lineTo(12, 22);
      case DockToolKind.laser:
        canvas.drawCircle(const Offset(16, 8), 2.5, Paint()..color = color);
        path..moveTo(3, 21)..lineTo(12, 12)
          ..moveTo(16, 3)..lineTo(16, 1.5)..moveTo(21, 8)..lineTo(22.5, 8)
          ..moveTo(11, 8)..lineTo(9.5, 8)..moveTo(16, 13)..lineTo(16, 14.5)
          ..moveTo(19.5, 4.5)..lineTo(21, 3);
      case DockToolKind.erasePart || DockToolKind.eraseStroke:
        path..moveTo(3, 13)..lineTo(14, 2)..lineTo(22, 10)..lineTo(11, 21)..lineTo(8, 21)
          ..lineTo(3, 16)..close()..moveTo(7, 9)..lineTo(15, 17)..moveTo(9, 21)..lineTo(22, 21);
        if (kind == DockToolKind.eraseStroke) path..moveTo(10, 6)..lineTo(18, 14);
      case DockToolKind.box:
        path..addRect(const Rect.fromLTWH(3, 3, 11, 11))..moveTo(16, 9)
          ..arcToPoint(const Offset(9, 16), radius: const Radius.circular(6), largeArc: true);
      case DockToolKind.line || DockToolKind.arrow:
        path..moveTo(4, 20)..lineTo(20, 4);
        if (kind == DockToolKind.arrow) path..moveTo(7, 4)..lineTo(20, 4)..lineTo(20, 17);
      case DockToolKind.ellipse:
        path.addOval(const Rect.fromLTWH(2, 5, 20, 14));
      case DockToolKind.rectangle:
        path.addRect(const Rect.fromLTWH(3, 5, 18, 14));
      case DockToolKind.lasso:
        path..moveTo(5, 17)..cubicTo(-3, 9, 9, 1, 17, 5)..cubicTo(25, 9, 22, 20, 11, 19)
          ..quadraticBezierTo(4, 18, 5, 14)..quadraticBezierTo(6, 11, 9, 15)..quadraticBezierTo(11, 18, 5, 22);
      case DockToolKind.text:
        path..moveTo(4, 7)..lineTo(4, 4)..lineTo(20, 4)..lineTo(20, 7)..moveTo(12, 4)
          ..lineTo(12, 20)..moveTo(8, 20)..lineTo(16, 20);
      case DockToolKind.hand:
        path.moveTo(6, 12);
        for (final (i, y) in [5.0, 3.0, 4.0, 7.0].indexed) {
          path..lineTo(6 + 3.2 * i, y)..relativeArcToPoint(const Offset(3.2, 0), radius: const Radius.circular(1.6))
            ..lineTo(6 + 3.2 * (i + 1), i == 3 ? 15 : 10);
        }
        path..quadraticBezierTo(19, 22, 12, 22)..quadraticBezierTo(8, 22, 6, 18)..lineTo(3, 12)
          ..quadraticBezierTo(3, 9, 6, 12)..lineTo(9, 15);
    }
    canvas.drawPath(path, stroke);
  }

  @override
  bool shouldRepaint(_ToolIcon old) => old.kind != kind || old.color != color;
}

class DockToolPainter extends CustomPainter {
  const DockToolPainter({required this.kind, required this.tokens});

  final DockToolKind kind;
  final BrandTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    final artwork = kind.upright ? const Size.square(24) : const Size(30, 64);
    final scale = math.min(size.width / artwork.width, size.height / artwork.height);
    canvas.translate((size.width - artwork.width * scale) / 2, (size.height - artwork.height * scale) / 2);
    canvas.scale(scale);
    final body = Paint()..color = tokens.surface;
    final edge = Paint()
      ..color = tokens.ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..strokeJoin = StrokeJoin.round;
    void shape(Path path) {
      canvas.drawPath(path, body);
      canvas.drawPath(path, edge);
    }

    switch (kind) {
      case DockToolKind.laser:
        _ToolIcon(kind, tokens.ink).paint(canvas, artwork);
      case DockToolKind.dashed:
      case DockToolKind.ballpoint:
        shape(Path()..addRRect(RRect.fromLTRBR(6, 28, 24, 62, const Radius.circular(3))));
        shape(Path()..moveTo(9, 27)..lineTo(13.5, 15)..lineTo(16.5, 15)..lineTo(21, 27)..close());
        if (kind == DockToolKind.dashed) {
          for (final y in [2.0, 9.0]) {
            shape(Path()..addRRect(RRect.fromLTRBR(13, y, 17, y + 4, const Radius.circular(2))));
          }
        } else {
          shape(Path()..addOval(Rect.fromCircle(center: const Offset(15, 10), radius: 3)));
        }
      case DockToolKind.pen:
        shape(Path()..addRRect(RRect.fromLTRBR(6, 28, 24, 62, const Radius.circular(3))));
        shape(Path()
          ..moveTo(8, 28)
          ..lineTo(15, 8)
          ..lineTo(22, 28)
          ..close());
        canvas.drawLine(const Offset(15, 9), const Offset(15, 22), edge);
        canvas.drawCircle(const Offset(15, 22), 1.8, Paint()..color = tokens.ink);
      case DockToolKind.highlighter:
        shape(Path()..addRRect(RRect.fromLTRBR(4, 28, 26, 62, const Radius.circular(4))));
        shape(Path()
          ..moveTo(7, 28)
          ..lineTo(9, 17)
          ..lineTo(21, 17)
          ..lineTo(23, 28)
          ..close());
        shape(Path()
          ..moveTo(10, 17)
          ..lineTo(11, 9)
          ..lineTo(20, 12)
          ..lineTo(20, 17)
          ..close());
      case DockToolKind.erasePart:
        shape(Path()
          ..moveTo(5, 62)
          ..lineTo(5, 17)
          ..arcToPoint(const Offset(25, 17), radius: const Radius.circular(10))
          ..lineTo(25, 62)
          ..close());
      case DockToolKind.eraseStroke:
        shape(strokeEraser);
      case DockToolKind.lasso:
        canvas.translate(-3.3, 11);
        canvas.scale(1.2);
        _dashed(canvas, lasso, edge..strokeWidth = 2.2, body);
      case DockToolKind.rectangle:
        canvas.translate(-3, 11.6);
        canvas.scale(1.2);
        _dashed(canvas, Path()..addRect(const Rect.fromLTWH(3, 6, 24, 22)), edge..strokeWidth = 2, body);
        final handle = Paint()
          ..color = tokens.ink
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4;
        for (final c in const [Offset(3, 6), Offset(27, 6), Offset(3, 28), Offset(27, 28)]) {
          final r = Rect.fromCenter(center: c, width: 4.8, height: 4.8);
          canvas.drawRect(r, body);
          canvas.drawRect(r, handle);
        }
      case DockToolKind.line || DockToolKind.arrow || DockToolKind.box || DockToolKind.ellipse:
        final outline = switch (kind) {
          DockToolKind.line => Path()..moveTo(4, 43)..lineTo(26, 21),
          DockToolKind.arrow => Path()..moveTo(4, 43)..lineTo(26, 21)..moveTo(12, 21)..lineTo(26, 21)..lineTo(26, 35),
          DockToolKind.box => Path()..addRect(const Rect.fromLTRB(3, 21, 27, 43)),
          _ => Path()..addOval(const Rect.fromLTRB(2, 21, 28, 43)),
        };
        edge
          ..strokeWidth = 6.4
          ..strokeCap = StrokeCap.round;
        canvas.drawPath(outline, edge);
        canvas.drawPath(outline, edge..color = tokens.surface..strokeWidth = 4);
      case DockToolKind.text:
        shape(Path()
          ..addPolygon(const [
            Offset(4, 3.5), Offset(20, 3.5), Offset(20, 8.5), Offset(17.5, 8.5), Offset(17.5, 6.5), Offset(13.5, 6.5),
            Offset(13.5, 18), Offset(15.5, 18), Offset(15.5, 20.5), Offset(8.5, 20.5), Offset(8.5, 18), Offset(10.5, 18),
            Offset(10.5, 6.5), Offset(6.5, 6.5), Offset(6.5, 8.5), Offset(4, 8.5),
          ], true));
      case DockToolKind.hand:
        const fingertip = Radius.circular(1.4);
        edge
          ..strokeWidth = 1.25
          ..strokeCap = StrokeCap.round;
        shape(Path()
          ..moveTo(8, 12)
          ..lineTo(8, 5)
          ..arcToPoint(const Offset(10.8, 5), radius: fingertip)
          ..lineTo(10.8, 10)
          ..lineTo(10.8, 3)
          ..arcToPoint(const Offset(13.6, 3), radius: fingertip)
          ..lineTo(13.6, 10)
          ..lineTo(13.6, 4)
          ..arcToPoint(const Offset(16.4, 4), radius: fingertip)
          ..lineTo(16.4, 11)
          ..lineTo(16.4, 7)
          ..arcToPoint(const Offset(19.2, 7), radius: fingertip)
          ..lineTo(19.2, 14.6)
          ..relativeCubicTo(0, 4, -2.6, 7, -6.5, 7)
          ..relativeLineTo(-0.3, 0)
          ..relativeCubicTo(-2.5, 0, -4.3, -1.5, -5.7, -3.5)
          ..relativeLineTo(-3.5, -5)
          ..relativeArcToPoint(const Offset(2.1, -2.1), radius: const Radius.circular(1.5))
          ..relativeLineTo(2.7, 2.5)
          ..close());
    }
  }

  static final strokeEraser = Path()
    ..moveTo(5, 62)
    ..lineTo(5, 24)
    ..lineTo(25, 10)
    ..lineTo(25, 62)
    ..close();

  static final lasso = Path()
    ..moveTo(14, 30)
    ..cubicTo(7, 30.5, 2, 26, 3, 19)
    ..cubicTo(3.5, 12, 6, 6, 12, 5)
    ..cubicTo(16, 4.5, 17, 8.5, 21, 6.5)
    ..cubicTo(26, 4, 29, 10, 27, 17)
    ..cubicTo(25.5, 23, 23, 29.5, 14, 30)
    ..close();

  static void _dashed(Canvas canvas, Path path, Paint stroke, Paint fill) {
    canvas.drawPath(path, fill);
    for (final metric in path.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 6.2) {
        canvas.drawPath(metric.extractPath(d, d + 3.6), stroke);
      }
    }
  }

  @override
  bool shouldRepaint(DockToolPainter old) => old.kind != kind || old.tokens != tokens;
}
