import 'dart:async';

import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../src/rust/api.dart' show Tool;
import '../theme/brand.dart';
import 'canvas_dock.dart';
import 'canvas_layout.dart';
import 'canvas_overlays.dart';
import 'tool_controls.dart';

class CompactDock extends StatefulWidget {
  const CompactDock({
    super.key,
    required this.layout,
    required this.dock,
    required this.controls,
    required this.focus,
    required this.panelKey,
    required this.drawing,
    required this.onEraser,
    required this.onFull,
    required this.actions,
  });

  final CanvasChromeLayout layout;
  final CanvasDock dock;
  final ToolControls controls;
  final FocusNode focus;
  final Key panelKey;
  final bool drawing;
  final VoidCallback onEraser;
  final VoidCallback onFull;
  final List<(String, IconData, VoidCallback?)> actions;

  @override
  State<CompactDock> createState() => _CompactDockState();
}

class _CompactDockState extends State<CompactDock> {
  (int, int)? _press;

  void _discard(PointerEvent event) {
    if (_press?.$1 == event.pointer) _press = null;
  }

  @override
  Widget build(BuildContext context) {
    final CompactDock(:layout, :dock, :controls, :focus, :panelKey, :drawing, :onEraser, :onFull, :actions) = widget;
    final tokens = BrandTokens.of(context);
    final size = layout.cell;
    final tools = dock.tools(tokens);
    final active = tools.firstWhere((t) => t.$6);
    final open = controls.panel == CompactPanel.tools;
    final target = open ? null : controls.selectedText?.call();
    final vertical = layout.vertical;
    final brush = dock.selectedTool == Tool.highlight ? dock.highlighter : dock.pen;
    final width = brush.$2.toStringAsFixed(brush.$2 % 1 == 0 ? 0 : 1);
    Widget cell(
      String label,
      Widget child,
      VoidCallback? press, {
      bool selected = false,
      bool? expanded,
      FocusNode? node,
      bool autofocus = false,
      bool menu = false,
      TextSpan? tooltip,
    }) => Semantics(
      button: true,
      enabled: press != null,
      selected: selected,
      expanded: expanded,
      label: label,
      excludeSemantics: true,
      onTap: press,
      child: Tooltip(
        message: tooltip == null ? label : null,
        richMessage: tooltip,
        child: InkWell(
          focusNode: node,
          autofocus: autofocus,
          onTap: press,
          onTapUp: node == focus ? (_) {
            controls.toolsText = _press?.$2;
            _press = null;
          } : null,
          onTapCancel: node == focus ? () => _press = null : null,
          borderRadius: BorderRadius.circular(22),
          child: FocusRing(child: SizedBox(
            width: menu ? 76 : size,
            height: menu ? 62 : size,
            child: Center(
              child: menu
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        child,
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            label,
                            style: TextStyle(
                              color: tokens.ink,
                              fontSize: 12,
                              fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                            ),
                          ),
                        ),
                      ],
                    )
                  : child,
            ),
          )),
        ),
      ),
    );
    Widget tip(DockToolKind kind, Color color, bool selected) => DecoratedBox(
      decoration: BoxDecoration(shape: BoxShape.circle, color: selected ? color : Colors.transparent,
          border: selected ? Border.all(color: tokens.accent, width: 2) : null),
      child: SizedBox.square(
        dimension: 36,
        child: Center(
          child: RotatedBox(
            quarterTurns:
                kind.upright ||
                    [DockToolKind.line, DockToolKind.arrow, DockToolKind.box, DockToolKind.ellipse].contains(kind)
                ? 0
                : dock.turns,
            child: CustomPaint(
              size: kind.upright ? const Size.square(24) : const Size(20, 32),
              painter: DockToolPainter(
                kind: kind,
                tokens: selected && kind == DockToolKind.highlighter ? tokens.copyWith(ink: swatchInk(color)) : tokens,
              ),
            ),
          ),
        ),
      ),
    );
    void choose(VoidCallback select) {
      controls.close();
      select();
    }

    final eraser = tools.firstWhere((t) => t.$1 != null && isEraserTool(t.$1!));
    final buttons = [
      Listener(
        onPointerDown: (event) {
          if (event.buttons == kPrimaryButton && target != null) _press ??= (event.pointer, target);
        },
        onPointerUp: (event) => scheduleMicrotask(() => _discard(event)),
        onPointerCancel: _discard,
        child: cell(
          'Tools, ${active.$3}',
          tip(active.$2, active.$5, true),
          () => controls.togglePanel(CompactPanel.tools),
          node: focus,
          expanded: open,
        ),
      ),
      cell('Eraser', tip(eraser.$2, eraser.$5, eraser.$6), onEraser, selected: eraser.$6),
      cell(
        'Color and width, ${controls.prefs.brushPresets.colorName(brush.$1)}, $width px',
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Color(brush.$1),
                border: Border.all(color: tokens.graphite),
              ),
            ),
            Text(width, style: TextStyle(fontSize: 11, color: tokens.ink)),
          ],
        ),
        controls.toggleStyle,
        expanded: controls.styleOpen,
      ),
      for (final (name, icon, enabled, action) in [
        ('Undo', Icons.undo, dock.canUndo, dock.onUndo),
        ('Redo', Icons.redo, dock.canRedo, dock.onRedo),
      ])
        cell(
          name,
          Icon(icon, color: enabled ? tokens.ink : tokens.grip),
          enabled
              ? () {
                  controls.close();
                  action?.call();
                }
              : null,
        ),
      cell('Expand toolbar', Icon(Icons.open_in_full, color: tokens.ink, size: 19), onFull),
    ];
    return Stack(
      children: [
        Positioned.fromRect(
          rect: layout.compactRect,
          child: Material(
            key: dock.dockKey,
            color: tokens.surface,
            elevation: 3,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(22),
              side: BorderSide(color: tokens.line),
            ),
            child: AbsorbPointer(
              absorbing: drawing,
              child: Wrap(direction: vertical ? Axis.vertical : Axis.horizontal, children: buttons),
            ),
          ),
        ),
        if (open)
          ToolControlsSlot(
            layout: layout,
            child: FocusScope(
              autofocus: true,
              child: CallbackShortcuts(
                bindings: {
                  for (final (key, direction) in [
                    (LogicalKeyboardKey.arrowLeft, TraversalDirection.left),
                    (LogicalKeyboardKey.arrowRight, TraversalDirection.right),
                    (LogicalKeyboardKey.arrowUp, TraversalDirection.up),
                    (LogicalKeyboardKey.arrowDown, TraversalDirection.down),
                  ])
                    SingleActivator(key): () => FocusManager.instance.primaryFocus?.focusInDirection(direction),
                },
                child: Material(
                  key: panelKey,
                  color: tokens.surface,
                  elevation: 6,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                    side: BorderSide(color: tokens.line),
                  ),
                  child: SingleChildScrollView(
                    child: SizedBox(
                      width: 324,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('Tools', style: Theme.of(context).textTheme.titleSmall),
                            Wrap(
                              alignment: WrapAlignment.center,
                              children: [
                                for (final (tool, kind, name, _, color, selected) in tools)
                                  cell(
                                    name,
                                    tip(kind, color, selected),
                                    tool == Tool.text ? dock.actionFor(tool, kind) : () => choose(dock.actionFor(tool, kind)),
                                    selected: selected,
                                    autofocus: selected,
                                    menu: true,
                                    tooltip: kind == DockToolKind.hand ? dock.handTooltip : null,
                                  ),
                              ],
                            ),
                            Divider(color: tokens.divider),
                            for (final (name, icon, action) in actions)
                              ListTile(
                                minTileHeight: 44,
                                leading: Icon(icon),
                                title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                onTap: action == null
                                    ? null
                                    : () {
                                        controls.close();
                                        action();
                                      },
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
