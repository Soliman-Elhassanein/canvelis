import 'package:flutter/material.dart';

import '../theme/brand.dart';

class ColorPickerPanel extends StatefulWidget {
  const ColorPickerPanel({super.key, required this.initial, required this.onAdd, required this.onCancel});

  final Color initial;
  final ValueChanged<Color> onAdd;
  final VoidCallback onCancel;

  @override
  State<ColorPickerPanel> createState() => _ColorPickerPanelState();
}

class _ColorPickerPanelState extends State<ColorPickerPanel> {
  late HSVColor _hsv = HSVColor.fromColor(widget.initial.withValues(alpha: 1));
  late final _hex = TextEditingController(text: _hexOf(_hsv.toColor()));

  static String _hexOf(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor next) => setState(() {
    _hsv = next;
    _hex.text = _hexOf(next.toColor());
  });

  void _typed(String text) {
    final digits = text.trim().replaceFirst('#', '');
    if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(digits)) return;
    setState(() => _hsv = HSVColor.fromColor(Color(int.parse(digits, radix: 16)).withValues(alpha: 1)));
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final color = _hsv.toColor();
    Widget knob(Color fill) => Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 1, spreadRadius: 0.5)],
      ),
    );
    return Column(key: const ValueKey('color-picker'), mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      LayoutBuilder(builder: (context, box) {
        const height = 120.0;
        void pick(Offset at) => _set(_hsv
            .withSaturation((at.dx / box.maxWidth).clamp(0.0, 1.0))
            .withValue(1 - (at.dy / height).clamp(0.0, 1.0)));
        return Semantics(
          label: 'Color shade',
          child: GestureDetector(
            key: const ValueKey('color-picker-shade'),
            onPanDown: (d) => pick(d.localPosition),
            onPanUpdate: (d) => pick(d.localPosition),
            child: SizedBox(
              height: height,
              child: Stack(clipBehavior: Clip.none, children: [
                Positioned.fill(child: DecoratedBox(decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  color: HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                ))),
                Positioned.fill(child: DecoratedBox(decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  gradient: const LinearGradient(colors: [Colors.white, Colors.transparent]),
                ))),
                Positioned.fill(child: DecoratedBox(decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  gradient: const LinearGradient(
                    begin: Alignment.bottomCenter, end: Alignment.topCenter, colors: [Colors.black, Colors.transparent]),
                ))),
                Positioned(left: _hsv.saturation * box.maxWidth - 9, top: (1 - _hsv.value) * height - 9, child: knob(color)),
              ]),
            ),
          ),
        );
      }),
      LayoutBuilder(builder: (context, box) {
        void pick(Offset at) => _set(_hsv.withHue((at.dx / box.maxWidth).clamp(0.0, 1.0) * 360));
        return Semantics(
          label: 'Hue',
          child: GestureDetector(
            key: const ValueKey('color-picker-hue'),
            onPanDown: (d) => pick(d.localPosition),
            onPanUpdate: (d) => pick(d.localPosition),
            child: SizedBox(
              height: 32,
              child: Stack(alignment: Alignment.centerLeft, clipBehavior: Clip.none, children: [
                Container(height: 14, decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(7),
                  gradient: LinearGradient(colors: [
                    for (var hue = 0.0; hue <= 360; hue += 60) HSVColor.fromAHSV(1, hue, 1, 1).toColor(),
                  ]),
                )),
                Positioned(left: _hsv.hue / 360 * box.maxWidth - 9, child: knob(HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor())),
              ]),
            ),
          ),
        );
      }),
      Row(children: [
        Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(color: t.graphite.withValues(alpha: 0.6), width: 1.5),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: TextField(
          key: const ValueKey('color-picker-hex'),
          controller: _hex,
          onChanged: _typed,
          style: TextStyle(fontSize: 13, color: t.ink, fontFamily: 'monospace'),
          decoration: InputDecoration(
            isDense: true,
            labelText: 'Hex',
            filled: true,
            fillColor: t.desk,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
          ),
        )),
        const SizedBox(width: 6),
        OutlinedButton(
          onPressed: widget.onCancel,
          style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 10),
            foregroundColor: t.ink, side: BorderSide(color: t.line)),
          child: const Text('Cancel'),
        ),
        const SizedBox(width: 6),
        FilledButton(
          key: const ValueKey('color-picker-add'),
          onPressed: () => widget.onAdd(_hsv.toColor()),
          style: FilledButton.styleFrom(minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 12),
            backgroundColor: t.ink, foregroundColor: t.onInk),
          child: const Text('Add'),
        ),
      ]),
    ]);
  }
}
