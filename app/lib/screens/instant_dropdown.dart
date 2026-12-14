import 'package:flutter/material.dart';

import '../theme/brand.dart';

/// A select control with a unified soft filled box shape that opens its menu immediately on
/// click, tap, or keyboard activation.
class InstantDropdown<T> extends StatefulWidget {
  const InstantDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.isExpanded = false,
  });

  static const double cornerRadius = 8.0;
  static final BorderRadius shapeRadius = BorderRadius.circular(cornerRadius);

  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final bool isExpanded;

  @override
  State<InstantDropdown<T>> createState() => _InstantDropdownState<T>();
}

class _InstantDropdownState<T> extends State<InstantDropdown<T>> {
  bool _hovered = false;
  bool _open = false;

  int? get _selectedIndex {
    for (var i = 0; i < widget.items.length; i++) {
      if (widget.items[i].value == widget.value) return i;
    }
    return null;
  }

  Future<void> _openMenu(BuildContext context) async {
    final onChanged = widget.onChanged;
    if (onChanged == null || widget.items.isEmpty) return;
    final box = context.findRenderObject() as RenderBox?;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        box.localToGlobal(Offset.zero, ancestor: overlay),
        box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
      ),
      Offset.zero & overlay.size,
    );
    final t = BrandTokens.of(context);
    final selected = _selectedIndex;
    setState(() => _open = true);
    int? picked;
    try {
      picked = await showMenu<int>(
        context: context,
        position: position,
        initialValue: selected,
        color: t.surface,
        elevation: 4,
        shape: RoundedRectangleBorder(
          borderRadius: InstantDropdown.shapeRadius,
          side: BorderSide(color: t.line),
        ),
        popUpAnimationStyle: AnimationStyle.noAnimation,
        constraints: BoxConstraints(minWidth: box.size.width),
        items: [
          for (var i = 0; i < widget.items.length; i++)
            PopupMenuItem<int>(
              value: i,
              enabled: widget.items[i].enabled,
              height: 48,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: DefaultTextStyle.merge(
                      style: TextStyle(
                        fontWeight: i == selected ? FontWeight.w600 : FontWeight.w400,
                        color: widget.items[i].enabled ? t.ink : t.graphite,
                      ),
                      child: widget.items[i].child,
                    ),
                  ),
                  if (i == selected) ...[
                    const SizedBox(width: 8),
                    Icon(Icons.check, size: 18, color: t.ink),
                  ],
                ],
              ),
            ),
        ],
      );
    } finally {
      if (mounted) setState(() => _open = false);
    }
    if (picked != null) onChanged(widget.items[picked].value);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final enabled = widget.onChanged != null;
    final selected = _selectedIndex;
    final labelChild = selected != null ? widget.items[selected].child : const SizedBox.shrink();
    final content = Row(
      mainAxisSize: widget.isExpanded ? MainAxisSize.max : MainAxisSize.min,
      children: [
        widget.isExpanded ? Expanded(child: labelChild) : Flexible(child: labelChild),
        const SizedBox(width: 6),
        Icon(
          Icons.arrow_drop_down,
          color: enabled ? t.ink : t.graphite,
        ),
      ],
    );
    return Material(
      color: t.desk,
      shape: RoundedRectangleBorder(
        borderRadius: InstantDropdown.shapeRadius,
        side: BorderSide(color: (enabled && (_hovered || _open)) ? t.ink : t.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        button: true,
        enabled: enabled,
        child: InkWell(
          borderRadius: InstantDropdown.shapeRadius,
          onHover: enabled ? (hovered) => setState(() => _hovered = hovered) : null,
          onTap: enabled ? () => _openMenu(context) : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: widget.isExpanded ? null : 1.0,
              heightFactor: 1.0,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: DefaultTextStyle.merge(
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: enabled ? t.ink : t.graphite,
                  ),
                  child: content,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
