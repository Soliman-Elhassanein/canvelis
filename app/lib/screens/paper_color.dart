import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../settings.dart';
import '../theme/brand.dart';
import 'color_picker_panel.dart';

class PaperColorRow extends StatelessWidget {
  const PaperColorRow({
    super.key,
    required this.pattern,
    required this.value,
    required this.defaultColor,
    required this.colors,
    required this.onAdd,
    required this.onChanged,
  });

  final bool pattern;
  final int value;
  final int defaultColor;
  final List<int> colors;
  final ValueChanged<int>? onAdd;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final label = pattern ? 'Pattern color' : 'Paper color';
    return Row(
      children: [
        Expanded(
          child: Text(pattern ? label : 'Paper', style: TextStyle(fontSize: 13, color: t.ink)),
        ),
        Material(
          color: t.desk,
          borderRadius: BorderRadius.circular(9),
          child: Row(
            children: [
              TextButton(
                onPressed: () => onChanged(defaultColor),
                style: TextButton.styleFrom(
                  minimumSize: const Size(68, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  foregroundColor: t.ink,
                  textStyle: const TextStyle(fontSize: 12),
                ),
                child: const Text('Default'),
              ),
              MenuAnchor(
                style: MenuStyle(
                  backgroundColor: WidgetStatePropertyAll(t.surface),
                  padding: const WidgetStatePropertyAll(EdgeInsets.zero),
                  shape: WidgetStatePropertyAll(
                    RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                      side: BorderSide(color: t.line),
                    ),
                  ),
                ),
                menuChildren: [_Colors(row: this)],
                builder: (context, menu, _) => Tooltip(
                  message: label,
                  child: Material(
                    borderRadius: BorderRadius.circular(8),
                    color: t.accent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => menu.isOpen ? menu.close() : menu.open(),
                      child: SizedBox(
                        height: 32,
                        width: 56,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            _Dot(value),
                            Icon(
                              Icons.expand_more,
                              size: 16,
                              color: t.onAccent,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot(this.color);
  final int color;
  @override
  Widget build(BuildContext context) => Container(
    width: 21,
    height: 21,
    decoration: BoxDecoration(
      color: Color(color),
      shape: BoxShape.circle,
      border: Border.all(color: BrandTokens.of(context).edge),
    ),
  );
}

String _hex(int color) => color.toRadixString(16).substring(2).toUpperCase();

class _Colors extends StatefulWidget {
  const _Colors({required this.row});
  final PaperColorRow row;
  @override
  State<_Colors> createState() => _ColorsState();
}

class _ColorsState extends State<_Colors> {
  late int color = widget.row.value;
  bool spectrum = false;
  bool valid = true;
  static const labels = ['Hex', 'R', 'G', 'B'];
  String channel(int index) => index == 0 ? _hex(color) : ((color >> ((3 - index) * 8)) & 255).toString();
  late final fields = List.generate(4, (i) => TextEditingController(text: channel(i)));

  @override
  void dispose() {
    for (final field in fields) {
      field.dispose();
    }
    super.dispose();
  }

  void select(int next, [int? source]) {
    setState(() {
      color = next;
      valid = true;
    });
    for (var i = 0; i < 4; i++) {
      if (i != source) fields[i].text = channel(i);
    }
  }

  void switchTab(bool next) {
    spectrum = next;
    select(color);
  }

  void edit(int i, String text) {
    final value = int.tryParse(text, radix: i == 0 ? 16 : 10);
    if (value == null || (i == 0 ? text.length != 6 : value > 255)) {
      setState(() => valid = false);
      return;
    }
    final shift = (3 - i) * 8;
    select(i == 0 ? 0xff000000 | value : (color & ~(255 << shift)) | (value << shift), i);
  }

  void apply(int value, {bool save = false}) {
    final row = widget.row;
    MenuController.maybeOf(context)!.close();
    if (save) row.onAdd?.call(value);
    row.onChanged(value);
  }

  static int swatch(int x, int y) {
    if (y == 12) {
      final gray = (255 * (12 - x) / 12).round();
      return Color.fromARGB(255, gray, gray, gray).toARGB32();
    }
    return HSVColor.fromAHSV(
      1,
      x * 360 / 13,
      math.min(1.0, (y + 1) / 5),
      math.min(1.0, (12 - y) / 8),
    ).toColor().toARGB32();
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final row = widget.row;
    final presets = row.pattern ? PaperPalette.lineColors : PaperPalette.colors;
    final options = {for (final (name, value) in presets) value: name, for (final c in row.colors) c: _hex(c)};
    final save = row.onAdd != null && !options.containsKey(color);
    final side = math.min(254.0, MediaQuery.sizeOf(context).width - 60);
    return Container(
      width: side + 24,
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SegmentedButton<bool>(
            showSelectedIcon: false,
            style: SegmentedButton.styleFrom(
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              selectedBackgroundColor: t.accent,
              selectedForegroundColor: Theme.of(context).colorScheme.onPrimary,
            ),
            expandedInsets: EdgeInsets.zero,
            segments: const [
              ButtonSegment(value: false, label: Text('Swatches')),
              ButtonSegment(value: true, label: Text('Spectrum')),
            ],
            selected: {spectrum},
            onSelectionChanged: (s) => switchTab(s.first),
          ),
          const SizedBox(height: 8),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final entry in options.entries)
                Semantics(
                  label: "${row.pattern ? 'Line' : 'Paper'} color ${entry.value}",
                  button: true,
                  selected: entry.key == color,
                  child: InkWell(
                    onTap: () => apply(entry.key),
                    customBorder: const CircleBorder(),
                    child: Container(
                      margin: const EdgeInsets.all(2),
                      width: 30,
                      height: 30,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: entry.key == color ? Border.all(color: t.accent, width: 2) : null,
                      ),
                      child: _Dot(entry.key),
                    ),
                  ),
                ),
              IconButton(
                tooltip: 'Add custom color',
                style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.add, size: 19),
                onPressed: () => switchTab(true),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (spectrum)
            SizedBox(
              height: 236,
              child: SingleChildScrollView(
                child: ColorPickerPanel.live(initial: Color(color), onChanged: (c) => select(c.toARGB32())),
              ),
            )
          else ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: SizedBox.square(
                dimension: side,
                child: Column(
                  children: [
                    for (int y = 0; y < 13; y++)
                      Expanded(
                        child: Row(
                          children: [
                            for (int x = 0; x < 13; x++)
                              Expanded(
                                child: GestureDetector(
                                  onTap: () => select(swatch(x, y)),
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: Color(swatch(x, y)),
                                      border: color == swatch(x, y) ? Border.all(color: t.ink, width: 2) : null,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                _Dot(color),
                for (int i = 0; i < 4; i++)
                  Expanded(
                    flex: i == 0 ? 5 : 3,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 5),
                      child: TextField(
                        controller: fields[i],
                        style: const TextStyle(fontSize: 12),
                        keyboardType: i == 0 ? TextInputType.text : TextInputType.number,
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(i == 0 ? RegExp('[a-fA-F0-9]') : RegExp('[0-9]')),
                          LengthLimitingTextInputFormatter(i == 0 ? 6 : 3),
                        ],
                        decoration: InputDecoration(
                          labelText: labels[i],
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(7)),
                        ),
                        onChanged: (text) => edit(i, text),
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: valid ? () => apply(color, save: save) : null,
              child: Text(save ? 'Add color' : 'Apply'),
            ),
          ),
        ],
      ),
    );
  }
}
