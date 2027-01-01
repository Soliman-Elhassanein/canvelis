import 'package:flutter/material.dart';

import '../theme/brand.dart';

enum KitTone { filled, outlined, text }

class KitAction extends StatelessWidget {
  const KitAction(this.label, this.press, {super.key, this.tone = KitTone.text, this.danger = false, this.icon,
      this.child, this.tooltip, this.tooltipSpoken = true, this.size, this.style, this.focus, this.autofocus = false});

  final String label;
  final VoidCallback? press;
  final KitTone tone;
  final bool danger;
  final Widget? icon;
  final Widget? child;
  final String? tooltip;
  final bool tooltipSpoken;
  final Size? size;
  final ButtonStyle? style;
  final FocusNode? focus;
  final bool autofocus;

  ButtonStyle? _style(BuildContext context) {
    if (!danger && size == null) return style;
    final color = danger ? BrandTokens.of(context).danger : null;
    final own = switch (tone) {
      KitTone.filled => FilledButton.styleFrom(minimumSize: size, backgroundColor: color),
      KitTone.outlined => OutlinedButton.styleFrom(minimumSize: size, foregroundColor: color),
      KitTone.text => TextButton.styleFrom(minimumSize: size, foregroundColor: color),
    };
    return style?.merge(own) ?? own;
  }

  @override
  Widget build(BuildContext context) {
    final style = _style(context);
    final child = this.child ?? Text(label);
    final button = switch ((tone, icon)) {
      (KitTone.filled, null) =>
        FilledButton(onPressed: press, style: style, focusNode: focus, autofocus: autofocus, child: child),
      (KitTone.filled, final icon?) =>
        FilledButton.icon(onPressed: press, style: style, focusNode: focus, autofocus: autofocus, icon: icon, label: child),
      (KitTone.outlined, null) =>
        OutlinedButton(onPressed: press, style: style, focusNode: focus, autofocus: autofocus, child: child),
      (KitTone.outlined, final icon?) =>
        OutlinedButton.icon(onPressed: press, style: style, focusNode: focus, autofocus: autofocus, icon: icon, label: child),
      (KitTone.text, null) =>
        TextButton(onPressed: press, style: style, focusNode: focus, autofocus: autofocus, child: child),
      (KitTone.text, final icon?) =>
        TextButton.icon(onPressed: press, style: style, focusNode: focus, autofocus: autofocus, icon: icon, label: child),
    };
    return tooltip == null ? button : Tooltip(message: tooltip, excludeFromSemantics: !tooltipSpoken, child: button);
  }
}

class KitIconAction extends StatelessWidget {
  const KitIconAction(this.icon, this.label, this.press, {super.key, this.spoken, this.child, this.iconSize,
      this.iconColor, this.color, this.selected, this.filled = false, this.focus, this.autofocus = false,
      this.alignment, this.padding, this.constraints, this.style});

  final IconData? icon;
  final String? label;
  final VoidCallback? press;
  final String? spoken;
  final Widget? child;
  final double? iconSize;
  final Color? iconColor;
  final Color? color;
  final bool? selected;
  final bool filled;
  final FocusNode? focus;
  final bool autofocus;
  final AlignmentGeometry? alignment;
  final EdgeInsetsGeometry? padding;
  final BoxConstraints? constraints;
  final ButtonStyle? style;

  @override
  Widget build(BuildContext context) => (filled ? IconButton.filled : IconButton.new)(
    tooltip: label, onPressed: press, isSelected: selected, focusNode: focus, autofocus: autofocus,
    alignment: alignment, padding: padding, constraints: constraints, color: color, style: style,
    icon: child ?? Icon(icon, size: iconSize, color: iconColor, semanticLabel: spoken),
  );
}

class KitButton extends StatelessWidget {
  const KitButton(this.icon, this.label, this.press, {this.selected, this.focus, super.key});

  final IconData icon;
  final String label;
  final VoidCallback press;
  final bool? selected;
  final FocusNode? focus;

  @override
  Widget build(BuildContext context) {
    final fill = selected == true ? BrandTokens.of(context).selected : Colors.transparent;
    return SizedBox(width: 34, child: Center(child: KitIconAction(
      icon, label, press, selected: selected, focus: focus, iconSize: 18, padding: EdgeInsets.zero,
      style: IconButton.styleFrom(
        minimumSize: Size.zero, fixedSize: const Size.square(28),
        tapTargetSize: MaterialTapTargetSize.padded,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        foregroundColor: Theme.of(context).brightness == Brightness.dark ? Colors.white : Colors.black,
        backgroundColor: fill,
        overlayColor: fill,
      ),
    )));
  }
}

class KitPress extends StatelessWidget {
  const KitPress({super.key, required this.press, required this.child, this.button, this.label, this.hint, this.selected,
      this.expanded, this.grouped, this.spokenPress = false, this.replace, this.tooltip, this.richTooltip,
      this.tooltipDelay, this.tooltipSpoken = true, this.silent = false, this.round = false, this.radius, this.border,
      this.splashRadius, this.hoverColor, this.overlay, this.hover, this.focusChange, this.focus, this.autofocus = false,
      this.tapUp, this.tapCancel});

  final VoidCallback? press;
  final Widget child;
  final bool? button;
  final String? label;
  final String? hint;
  final bool? selected;
  final bool? expanded;
  final bool? grouped;
  final bool spokenPress;
  final bool? replace;
  final String? tooltip;
  final InlineSpan? richTooltip;
  final Duration? tooltipDelay;
  final bool tooltipSpoken;
  final bool silent;
  final bool round;
  final BorderRadius? radius;
  final ShapeBorder? border;
  final double? splashRadius;
  final Color? hoverColor;
  final WidgetStateProperty<Color?>? overlay;
  final ValueChanged<bool>? hover;
  final ValueChanged<bool>? focusChange;
  final FocusNode? focus;
  final bool autofocus;
  final GestureTapUpCallback? tapUp;
  final VoidCallback? tapCancel;

  Widget _ink() {
    final up = press == null ? null : tapUp;
    final cancel = press == null ? null : tapCancel;
    return round || splashRadius != null
        ? InkResponse(
            onTap: press, onHover: hover, onFocusChange: focusChange, onTapUp: up, onTapCancel: cancel,
            focusNode: focus, autofocus: autofocus, radius: splashRadius, borderRadius: radius, customBorder: border,
            hoverColor: hoverColor, overlayColor: overlay, excludeFromSemantics: silent, child: child,
          )
        : InkWell(
            onTap: press, onHover: hover, onFocusChange: focusChange, onTapUp: up, onTapCancel: cancel,
            focusNode: focus, autofocus: autofocus, borderRadius: radius, customBorder: border,
            hoverColor: hoverColor, overlayColor: overlay, excludeFromSemantics: silent, child: child,
          );
  }

  Widget _tipped(Widget child) => tooltip == null && richTooltip == null ? child : Tooltip(
    message: tooltip, richMessage: richTooltip, waitDuration: tooltipDelay,
    excludeFromSemantics: !tooltipSpoken, child: child,
  );

  @override
  Widget build(BuildContext context) {
    final replaces = replace ?? label != null;
    if ([button, label, hint, selected, expanded, grouped].every((value) => value == null) && !spokenPress) {
      return _tipped(_ink());
    }
    final described = Semantics(
      button: button, enabled: spokenPress ? press != null : null, selected: selected, expanded: expanded,
      inMutuallyExclusiveGroup: grouped, label: label, hint: hint, excludeSemantics: replaces,
      onTap: spokenPress && (replaces || silent) ? press : null, child: tooltipSpoken ? _ink() : _tipped(_ink()),
    );
    return tooltipSpoken ? _tipped(described) : described;
  }
}
