import 'package:flutter/material.dart';

import '../theme/brand.dart';

class FocusRing extends StatelessWidget {
  const FocusRing({super.key, required this.child, this.color});

  final Widget child;
  final Color? color;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(8),
      border: Focus.of(context).hasFocus ? Border.all(color: color ?? BrandTokens.of(context).accent, width: 2) : null,
    ),
    child: child,
  );
}

class MenuChoice extends StatelessWidget {
  const MenuChoice({super.key, required this.selected, required this.child, this.enabled = true});

  final bool selected;
  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Semantics(
      selected: selected,
      child: Container(
        alignment: AlignmentDirectional.centerStart,
        constraints: const BoxConstraints(minHeight: 28),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: selected ? t.selected : null,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: selected ? t.accent : Colors.transparent),
        ),
        child: DefaultTextStyle.merge(
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: enabled ? t.ink : t.graphite,
          ),
          child: child,
        ),
      ),
    );
  }
}

class PopoverCard extends StatelessWidget {
  const PopoverCard({super.key, this.clipBehavior = Clip.none, required this.child});

  final Clip clipBehavior;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      clipBehavior: clipBehavior,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.edge)),
      child: child,
    );
  }
}

class KitPanel extends StatelessWidget {
  const KitPanel({super.key, this.radius = const BorderRadius.all(Radius.circular(16)), this.clipBehavior = Clip.none,
      required this.child});

  final BorderRadius radius;
  final Clip clipBehavior;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 4,
      shadowColor: t.shadow.withValues(alpha: .22),
      clipBehavior: clipBehavior,
      shape: RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: t.line)),
      child: child,
    );
  }
}

enum KitLook { compactBar, compactPanel, status, hint, toast, command, prompt }

class KitSurface extends StatelessWidget {
  const KitSurface(this.look, {super.key, required this.child});

  final KitLook look;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    RoundedRectangleBorder rounded(double radius, Color line) =>
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius), side: BorderSide(color: line));
    final (color, elevation, shadow, shape) = switch (look) {
      KitLook.compactBar => (t.surface, 3.0, null, rounded(22, t.line)),
      KitLook.compactPanel => (t.surface, 6.0, null, rounded(18, t.line)),
      KitLook.status => (t.desk, 2.0, null, StadiumBorder(side: BorderSide(color: t.edge))),
      KitLook.hint => (t.ink, 3.0, null, const StadiumBorder()),
      KitLook.toast => (t.ink, 4.0, .3, rounded(14, t.line.withValues(alpha: .2))),
      KitLook.command => (t.surface, 12.0, .4, rounded(16, t.line)),
      KitLook.prompt => (t.surface, 3.0, null, StadiumBorder(side: BorderSide(color: t.line))),
    };
    return Material(
      color: color,
      elevation: elevation,
      shadowColor: shadow == null ? null : t.shadow.withValues(alpha: shadow),
      shape: shape,
      clipBehavior: look == KitLook.command ? Clip.antiAlias : Clip.none,
      child: child,
    );
  }
}

class KitCard extends StatelessWidget {
  const KitCard({super.key, this.margin = EdgeInsets.zero, required this.child});

  final EdgeInsets margin;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Card(
      elevation: 0,
      margin: margin,
      color: t.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: t.line)),
      child: child,
    );
  }
}
