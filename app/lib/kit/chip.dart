import 'package:flutter/material.dart';

class KitChip extends StatelessWidget {
  const KitChip(this.label, {super.key, required this.width, required this.press, required this.remove,
      required this.removeLabel, this.avatar});

  final String label;
  final double width;
  final VoidCallback? press;
  final VoidCallback? remove;
  final String removeLabel;
  final Widget? avatar;

  @override
  Widget build(BuildContext context) => InputChip(
    avatar: avatar,
    label: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: width),
      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
    onPressed: press,
    onDeleted: remove,
    deleteButtonTooltipMessage: removeLabel,
  );
}

class KitChoice extends StatelessWidget {
  const KitChoice(this.label, {super.key, required this.selected, required this.choose});

  final String label;
  final bool selected;
  final VoidCallback? choose;

  @override
  Widget build(BuildContext context) => ChoiceChip(
    label: Text(label), selected: selected, showCheckmark: false,
    onSelected: switch (choose) { final choose? => (_) => choose(), null => null },
  );
}

class KitTag extends StatelessWidget {
  const KitTag(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) => Chip(label: Text(label));
}

class KitCount extends StatelessWidget {
  const KitCount(this.count, {super.key, required this.child});

  final int count;
  final Widget child;

  @override
  Widget build(BuildContext context) => Badge.count(count: count, isLabelVisible: count > 0, child: child);
}
