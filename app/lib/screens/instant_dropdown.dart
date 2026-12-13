import 'package:flutter/material.dart';

import '../theme/brand.dart';

/// A select control that opens its menu immediately with [AnimationStyle.noAnimation] on click,
/// tap, or keyboard activation.
class InstantDropdown<T> extends StatelessWidget {
  const InstantDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.isExpanded = false,
    this.underline,
    this.borderRadius,
  });

  final T value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final bool isExpanded;
  final Widget? underline;
  final BorderRadius? borderRadius;

  int? get _selectedIndex {
    for (var i = 0; i < items.length; i++) {
      if (items[i].value == value) return i;
    }
    return null;
  }

  Future<void> _openMenu(BuildContext context) async {
    final onChanged = this.onChanged;
    if (onChanged == null || items.isEmpty) return;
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
    final picked = await showMenu<int>(
      context: context,
      position: position,
      initialValue: _selectedIndex,
      popUpAnimationStyle: AnimationStyle.noAnimation,
      constraints: BoxConstraints(minWidth: box.size.width),
      items: [
        for (var i = 0; i < items.length; i++)
          PopupMenuItem<int>(
            value: i,
            enabled: items[i].enabled,
            height: 48,
            child: items[i].child,
          ),
      ],
    );
    if (picked != null) onChanged(items[picked].value);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final selected = _selectedIndex;
    final labelChild = selected != null ? items[selected].child : const SizedBox.shrink();
    final content = Row(
      mainAxisSize: isExpanded ? MainAxisSize.max : MainAxisSize.min,
      children: [
        isExpanded ? Expanded(child: labelChild) : Flexible(child: labelChild),
        const SizedBox(width: 4),
        Icon(
          Icons.arrow_drop_down,
          color: onChanged != null ? t.ink : t.graphite,
        ),
      ],
    );
    final line = underline;
    return Material(
      type: MaterialType.transparency,
      child: Semantics(
        button: true,
        enabled: onChanged != null,
        child: InkWell(
          borderRadius: borderRadius ?? BorderRadius.circular(6),
          onTap: onChanged == null ? null : () => _openMenu(context),
          child: Stack(
            alignment: AlignmentDirectional.centerStart,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  widthFactor: isExpanded ? null : 1.0,
                  heightFactor: 1.0,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: DefaultTextStyle.merge(
                      style: TextStyle(fontSize: 15, color: onChanged != null ? t.ink : t.graphite),
                      child: content,
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: line ?? SizedBox(height: 1, child: ColoredBox(color: t.line)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
