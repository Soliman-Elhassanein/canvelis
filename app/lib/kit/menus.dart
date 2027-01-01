import 'package:flutter/material.dart';

class KitMenuItem<T> extends PopupMenuItem<T> {
  const KitMenuItem({super.key, super.value, super.enabled, super.height = 32, super.padding, required super.child});
}

class KitMenuButton<T> extends StatelessWidget {
  const KitMenuButton({super.key, required this.label, required this.items, required this.choose, this.icon,
      this.child, this.enabled = true, this.under = false, this.color, this.radius, this.constraints});

  final String label;
  final PopupMenuItemBuilder<T> items;
  final ValueChanged<T>? choose;
  final Widget? icon;
  final Widget? child;
  final bool enabled;
  final bool under;
  final Color? color;
  final BorderRadius? radius;
  final BoxConstraints? constraints;

  @override
  Widget build(BuildContext context) => PopupMenuButton<T>(
    tooltip: label, itemBuilder: items, onSelected: choose, icon: icon, enabled: enabled, color: color,
    position: under ? PopupMenuPosition.under : null, borderRadius: radius, constraints: constraints,
    popUpAnimationStyle: AnimationStyle.noAnimation, child: child,
  );
}

Future<T?> showKitMenu<T>({
  required BuildContext context,
  required RenderBox from,
  required Rect at,
  required List<PopupMenuEntry<T>> items,
  T? selected,
  double? elevation,
  BoxConstraints? constraints,
}) {
  final overlay = Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
  return showMenu<T>(
    context: context,
    position: RelativeRect.fromSize(Rect.fromPoints(
      from.localToGlobal(at.topLeft, ancestor: overlay),
      from.localToGlobal(at.bottomRight, ancestor: overlay),
    ), overlay.size),
    initialValue: selected,
    elevation: elevation,
    constraints: constraints,
    popUpAnimationStyle: AnimationStyle.noAnimation,
    items: items,
  );
}

class KitMenuAction extends StatelessWidget {
  const KitMenuAction(this.label, this.press, {super.key, this.icon, this.iconSize = 16, this.trailing, this.child,
      this.tooltip, this.tooltipSpoken = true, this.style, this.wraps = false, this.closes = true});

  final String label;
  final VoidCallback? press;
  final IconData? icon;
  final double iconSize;
  final Widget? trailing;
  final Widget? child;
  final String? tooltip;
  final bool tooltipSpoken;
  final ButtonStyle? style;
  final bool wraps;
  final bool closes;

  @override
  Widget build(BuildContext context) {
    final button = MenuItemButton(
      onPressed: press, style: style, closeOnActivate: closes, trailingIcon: trailing,
      overflowAxis: wraps ? Axis.vertical : Axis.horizontal,
      leadingIcon: icon == null ? null : Icon(icon, size: iconSize),
      child: child ?? Text(label),
    );
    return tooltip == null ? button : Tooltip(message: tooltip, excludeFromSemantics: !tooltipSpoken, child: button);
  }
}
