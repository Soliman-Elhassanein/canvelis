import 'package:flutter/material.dart';

import '../theme/brand.dart';

class _DropdownTheme extends InheritedTheme {
  const _DropdownTheme({required super.child});

  @override
  Widget wrap(BuildContext context, Widget child) => PopupMenuTheme(
    data: PopupMenuTheme.of(context).copyWith(
      shape: RoundedRectangleBorder(
        borderRadius: InstantDropdown.shapeRadius,
        side: BorderSide(color: BrandTokens.of(context).line),
      ),
    ),
    child: child,
  );

  @override
  bool updateShouldNotify(_DropdownTheme oldWidget) => false;
}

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
  bool _focused = false;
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
    final selected = _selectedIndex;
    setState(() => _open = true);
    int? picked;
    try {
      picked = await showMenu<int>(
        context: context,
        position: position,
        initialValue: selected,
        elevation: 4,
        popUpAnimationStyle: AnimationStyle.noAnimation,
        constraints: widget.isExpanded ? BoxConstraints.tightFor(width: box.size.width) : BoxConstraints(minWidth: box.size.width),
        items: [
          for (var i = 0; i < widget.items.length; i++)
            PopupMenuItem<int>(
              value: i,
              enabled: widget.items[i].enabled,
              height: 32,
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: MenuChoice(
                selected: i == selected,
                enabled: widget.items[i].enabled,
                child: widget.items[i].child,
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
  Widget build(BuildContext context) => _DropdownTheme(child: Builder(builder: _button));

  Widget _button(BuildContext context) {
    final t = BrandTokens.of(context);
    final enabled = widget.onChanged != null;
    final selected = _selectedIndex;
    final labelChild = selected != null ? widget.items[selected].child : const SizedBox.shrink();
    final content = Row(
      mainAxisSize: widget.isExpanded ? MainAxisSize.max : MainAxisSize.min,
      children: [
        if (widget.isExpanded)
          Expanded(child: DefaultTextStyle.merge(maxLines: 1, overflow: TextOverflow.ellipsis, child: labelChild))
        else
          Flexible(child: labelChild),
        const SizedBox(width: 2),
        Icon(
          Icons.arrow_drop_down,
          size: 16,
          color: enabled ? t.ink : t.graphite,
        ),
      ],
    );
    return Material(
      color: _open ? t.selected : _hovered ? t.hover : t.desk,
      shape: RoundedRectangleBorder(
        borderRadius: InstantDropdown.shapeRadius,
        side: BorderSide(color: (enabled && (_hovered || _open || _focused)) ? t.accent : t.edge, width: _focused ? 2 : 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        button: true,
        enabled: enabled,
        child: InkWell(
          borderRadius: InstantDropdown.shapeRadius,
          onFocusChange: (value) => setState(() => _focused = value),
          onHover: enabled ? (hovered) => setState(() => _hovered = hovered) : null,
          onTap: enabled ? () => _openMenu(context) : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 28),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: widget.isExpanded ? null : 1.0,
              heightFactor: 1.0,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                child: DefaultTextStyle.merge(
                  style: TextStyle(
                    fontSize: 13,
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
