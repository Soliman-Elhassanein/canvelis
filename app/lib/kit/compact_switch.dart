import 'package:flutter/material.dart';

class CompactSwitch extends StatelessWidget {
  const CompactSwitch({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 36,
    height: 28,
    child: FittedBox(
      child: Switch(value: value, onChanged: onChanged),
    ),
  );
}

class CompactSwitchTile extends StatelessWidget {
  const CompactSwitchTile({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final Widget title;
  final Widget? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      minTileHeight: 48,
      enabled: onChanged != null,
      title: title,
      subtitle: subtitle,
      onTap: onChanged == null ? null : () => onChanged!(!value),
      trailing: ExcludeFocus(child: CompactSwitch(value: value, onChanged: onChanged)),
    ),
  );
}
