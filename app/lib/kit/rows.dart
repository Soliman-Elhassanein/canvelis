import 'package:flutter/material.dart';

import '../theme/brand.dart';

enum _RowLook { plain, command, tab, section }

class KitRow extends StatelessWidget {
  const KitRow(this.label, this.press, {super.key, this.icon, this.end})
      : _look = _RowLook.plain, selected = false, detail = null;

  const KitRow.command(this.label, this.press, {super.key, required IconData this.icon})
      : _look = _RowLook.command, end = null, selected = false, detail = null;

  const KitRow.tab(this.label, this.press, {super.key, required IconData this.icon, required this.selected})
      : _look = _RowLook.tab, end = null, detail = null;

  const KitRow.section(this.label, this.press, {super.key, required IconData this.icon, required String this.detail})
      : _look = _RowLook.section, end = null, selected = false;

  final String label;
  final VoidCallback? press;
  final IconData? icon;
  final IconData? end;
  final bool selected;
  final String? detail;
  final _RowLook _look;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return switch (_look) {
      _RowLook.plain => ListTile(
        leading: icon == null ? null : Icon(icon), title: Text(label), trailing: end == null ? null : Icon(end), onTap: press,
      ),
      _RowLook.command => ListTile(
        minTileHeight: 44, leading: Icon(icon), onTap: press,
        title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      _RowLook.tab => Semantics(selected: selected, child: ListTile(
        minTileHeight: 48,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        selected: selected, selectedTileColor: t.selected, selectedColor: t.markerText,
        iconColor: t.graphite, textColor: t.ink,
        leading: Icon(icon, size: 20),
        title: Text(label, style: TextStyle(fontSize: 14, fontWeight: selected ? FontWeight.w700 : FontWeight.w500)),
        onTap: press,
      )),
      _RowLook.section => ListTile(
        minTileHeight: 72,
        contentPadding: const EdgeInsets.symmetric(horizontal: 20),
        leading: Icon(icon, color: t.graphite),
        title: Text(label, style: TextStyle(fontSize: 16, color: t.ink)),
        subtitle: Text(detail!, style: TextStyle(fontSize: 13, color: t.graphite)),
        onTap: press,
      ),
    };
  }
}

ValueChanged<bool?>? _decided(ValueChanged<bool>? change) => change == null ? null : (value) => change(value!);

class KitCheckRow extends StatelessWidget {
  const KitCheckRow(this.label, {super.key, required this.value, required this.change});

  final String label;
  final bool value;
  final ValueChanged<bool>? change;

  @override
  Widget build(BuildContext context) => CheckboxListTile(
    contentPadding: EdgeInsets.zero, dense: true, title: Text(label), value: value, onChanged: _decided(change));
}

class KitCheck extends StatelessWidget {
  const KitCheck(this.label, {super.key, required this.value, required this.change});

  final String label;
  final bool value;
  final ValueChanged<bool>? change;

  @override
  Widget build(BuildContext context) => Checkbox(semanticLabel: label, value: value, onChanged: _decided(change));
}

class KitFold extends StatelessWidget {
  const KitFold(this.label, {super.key, required this.children});

  final String label;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    minTileHeight: 40,
    shape: const Border(),
    collapsedShape: const Border(),
    title: Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink)),
    children: children,
  );
}
