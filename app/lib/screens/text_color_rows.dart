import 'package:flutter/material.dart';

import '../embeds/pdf_popup.dart' show ColorDot;
import '../settings.dart';
import '../theme/brand.dart';
import 'color_picker_panel.dart';
import 'text_colors.dart';

class TextColorRows extends StatefulWidget {
  const TextColorRows({super.key, required this.controls, required this.onPickColor});

  final TextColors controls;
  final Future<int?> Function() onPickColor;

  @override
  State<TextColorRows> createState() => _TextColorRowsState();
}

class _TextColorRowsState extends State<TextColorRows> {
  bool? _picker;

  Widget _row(bool background) {
    final label = background ? 'Background' : 'Font';
    final current = background ? widget.controls.backgroundColor : widget.controls.fontColor;
    final colors = <(String, int?)>[
      if (background) ('None', null),
      ('White', 0xffffffff),
      ('Dark', darkTextColor.toARGB32()),
      ...DrawingPresets.highlighter.colors.take(3),
    ];
    void choose(int? color) {
      setState(() => _picker = null);
      widget.controls.chooseTextColor(color, background: background);
    }
    final custom = colors.any((entry) => entry.$2 == current) ? null : current;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(label, style: TextStyle(color: BrandTokens.of(context).graphite, fontSize: 13, fontWeight: FontWeight.w500)),
      Row(children: [
        for (final (name, color) in colors)
          Expanded(child: IconButton(
            tooltip: '$label: $name',
            padding: EdgeInsets.zero,
            icon: ColorDot(color: color == null ? null : Color(color), chosen: current == color),
            onPressed: () => choose(color),
          )),
        Expanded(child: IconButton(
          tooltip: 'Custom ${label.toLowerCase()} color',
          padding: EdgeInsets.zero,
          onPressed: () => setState(() => _picker = _picker == background ? null : background),
          icon: Container(
            width: 26, height: 26, alignment: Alignment.center,
            decoration: const BoxDecoration(shape: BoxShape.circle, gradient: SweepGradient(colors: [
              Colors.red, Colors.yellow, Colors.green, Colors.blue, Colors.purple, Colors.red,
            ])),
            child: custom == null ? null : Container(width: 18, height: 18,
                decoration: BoxDecoration(shape: BoxShape.circle, color: Color(custom), border: Border.all(color: Colors.white))),
          ),
        )),
        if (!background) const Spacer(),
      ]),
    ]);
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    child: Column(mainAxisSize: MainAxisSize.min, children: [
      _row(false),
      _row(true),
      if (_picker case final background?) ColorPickerPanel(
        key: ValueKey(background),
        initial: Color((background ? widget.controls.backgroundColor : widget.controls.fontColor) ?? DrawingPresets.darkInk),
        full: true,
        onPick: widget.onPickColor,
        onCancel: () => setState(() => _picker = null),
        onAdd: (color) {
          setState(() => _picker = null);
          widget.controls.chooseTextColor(color.toARGB32(), background: background);
        },
      ),
    ]),
  );
}
