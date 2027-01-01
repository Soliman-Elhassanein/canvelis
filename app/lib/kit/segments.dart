import 'package:flutter/material.dart';

class KitSegments<T extends Object> extends StatelessWidget {
  const KitSegments({super.key, required this.options, required this.selected, required this.choose, this.style,
      this.stretch = false});

  final Map<T, String> options;
  final T selected;
  final ValueChanged<T>? choose;
  final ButtonStyle? style;
  final bool stretch;

  @override
  Widget build(BuildContext context) => SegmentedButton<T>(
    showSelectedIcon: false,
    expandedInsets: stretch ? EdgeInsets.zero : null,
    style: style,
    segments: [for (final MapEntry(:key, :value) in options.entries) ButtonSegment(value: key, label: Text(value))],
    selected: {selected},
    onSelectionChanged: switch (choose) { final choose? => (values) => choose(values.single), null => null },
  );
}
