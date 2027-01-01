import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'panel.dart';

const _menuWidth = 212.0;
const _buttonShape = RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(8)));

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
    return SizedBox(width: 34, child: Center(child: IconButton(
      focusNode: focus, tooltip: label, padding: EdgeInsets.zero,
      style: IconButton.styleFrom(
        minimumSize: Size.zero, fixedSize: const Size.square(28),
        tapTargetSize: MaterialTapTargetSize.padded,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        foregroundColor: Theme.of(context).brightness == Brightness.dark ? Colors.white : Colors.black,
        backgroundColor: fill,
        overlayColor: fill,
      ),
      isSelected: selected, icon: Icon(icon, size: 18), onPressed: press,
    )));
  }
}

class KitMenu extends StatefulWidget {
  const KitMenu({super.key, required this.controller, required this.describe, required this.onPress,
      this.spoken, this.slot, this.focus, this.tapGroup});

  final MenuController controller;
  final PanelDescription Function(BuildContext anchor) describe;
  final ValueChanged<PanelPress> onPress;
  final String? Function(String control)? spoken;
  final Widget Function(String control)? slot;
  final FocusNode? focus;
  final Object? tapGroup;

  @override
  State<KitMenu> createState() => _KitMenuState();
}

class _KitMenuState extends State<KitMenu> {
  final _moreKey = GlobalKey();
  String? _reported;

  void _report(PanelDescription panel, String? problem) {
    if (problem == _reported) return;
    _reported = problem;
    if (problem == null) return;
    FlutterError.reportError(FlutterErrorDetails(
      exception: FormatException('Panel ${panel.id}: $problem'),
      library: 'canvelis kit',
      context: ErrorDescription('while reading a panel description'),
    ));
  }

  ButtonStyle _itemStyle(BrandTokens t, {bool danger = false}) {
    bool active(Set<WidgetState> states) => states.contains(WidgetState.hovered) || states.contains(WidgetState.focused);
    final ink = WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.disabled)
        ? t.grip : danger ? t.danger : active(states) ? t.actionFill : t.ink);
    return MenuItemButton.styleFrom(
      minimumSize: const Size(0, 32), maximumSize: const Size(_menuWidth - 12, double.infinity),
      padding: const EdgeInsets.symmetric(horizontal: 9),
      shape: _buttonShape, side: BorderSide.none, tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(fontSize: 13, fontWeight: FontWeight.w400),
    ).copyWith(
      foregroundColor: ink, iconColor: ink,
      overlayColor: const WidgetStatePropertyAll(Colors.transparent),
      backgroundColor: WidgetStateProperty.resolveWith((states) =>
          active(states) ? (danger ? t.danger.withValues(alpha: .09) : t.selected) : Colors.transparent),
    );
  }

  Widget _item(BrandTokens t, PanelDescription panel, PanelButton button) => MenuItemButton(
    onPressed: () => widget.onPress((panel: panel.id, control: button.id)),
    style: button.danger ? _itemStyle(t, danger: true) : null,
    leadingIcon: Icon(button.icon, size: 16),
    overflowAxis: Axis.vertical,
    child: Text(button.label, semanticsLabel: widget.spoken?.call(button.id) ?? button.label),
  );

  Widget _side(BrandTokens t, PanelDescription panel, PanelButton button) => IconButton(
    tooltip: button.label,
    style: IconButton.styleFrom(
      minimumSize: Size.zero, fixedSize: const Size(34, 32),
      padding: EdgeInsets.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      backgroundColor: t.desk, hoverColor: t.selected,
      shape: _buttonShape, side: BorderSide(color: t.line),
    ),
    onPressed: () {
      widget.controller.close();
      widget.onPress((panel: panel.id, control: button.id));
    },
    icon: Icon(button.icon, size: 19),
  );

  Widget _control(BrandTokens t, PanelDescription panel, PanelControl control) {
    Widget held(String id, Widget child) =>
        TapRegion(key: ValueKey((#panelControl, id)), groupId: widget.tapGroup, child: child);
    return switch (control) {
      PanelDivider() => Divider(height: 14, color: t.line, thickness: 1),
      PanelSlot(:final id) => held(id, widget.slot?.call(id) ?? const SizedBox.shrink()),
      PanelButton(:final id) => held(id, _item(t, panel, control)),
      PanelRow(:final main, :final side) => held(main.id, SizedBox(width: _menuWidth - 12, child: Row(spacing: 5, children: [
        Expanded(child: _item(t, panel, main)),
        if (side != null) _side(t, panel, side),
      ]))),
    };
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final panel = widget.describe(context);
    final problem = panel.problem;
    _report(panel, problem);
    if (problem != null) return const SizedBox.shrink();
    return MenuButtonTheme(
      data: MenuButtonThemeData(style: _itemStyle(t)),
      child: MenuAnchor(
        controller: widget.controller,
        alignmentOffset: const Offset(-_menuWidth, 6),
        style: MenuStyle(
          alignment: AlignmentDirectional.bottomEnd,
          fixedSize: const WidgetStatePropertyAll(Size.fromWidth(_menuWidth)),
          padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
          shape: const WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(14)))),
          side: WidgetStatePropertyAll(BorderSide(color: t.line)),
          backgroundColor: WidgetStatePropertyAll(t.surface),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          shadowColor: WidgetStatePropertyAll(t.shadow.withValues(alpha: .18)),
          elevation: const WidgetStatePropertyAll(8),
        ),
        builder: (_, menu, _) => TooltipVisibility(
          visible: !menu.isOpen,
          child: Center(child: Tooltip(message: 'More', child: IconButton(
            key: _moreKey,
            focusNode: widget.focus,
            style: IconButton.styleFrom(
              minimumSize: Size.zero, fixedSize: const Size.square(30), padding: EdgeInsets.zero,
              shape: _buttonShape, tapTargetSize: MaterialTapTargetSize.padded,
              backgroundColor: menu.isOpen ? t.selected : null,
              foregroundColor: menu.isOpen ? t.actionFill : null,
              hoverColor: t.selected,
            ),
            icon: const Icon(Icons.more_horiz, size: 20),
            onPressed: menu.isOpen ? menu.close : menu.open,
          ))),
        ),
        menuChildren: [for (final control in panel.controls) _control(t, panel, control)],
      ),
    );
  }
}
