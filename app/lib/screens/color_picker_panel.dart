import 'package:flutter/material.dart';

import '../theme/brand.dart';

class _Dropper extends CustomPainter {
  _Dropper(this.ink);

  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 1.6;
    final path = Path()
      ..moveTo(13, 5)
      ..lineTo(16, 2)
      ..cubicTo(19, -1, 24, 4, 21, 7)
      ..lineTo(18, 10)
      ..quadraticBezierTo(19.5, 11.5, 17.5, 12.5)
      ..quadraticBezierTo(17, 13, 16, 12)
      ..lineTo(11, 7)
      ..cubicTo(9, 5, 11.5, 3.5, 13, 5)
      ..lineTo(14.5, 6.5)
      ..moveTo(11.5, 7.5)
      ..lineTo(4.5, 14.5)
      ..quadraticBezierTo(3.7, 15.3, 4, 16.5)
      ..lineTo(3, 17.5)
      ..lineTo(4.5, 19)
      ..lineTo(5.5, 18)
      ..quadraticBezierTo(6.7, 18.3, 7.5, 17.5)
      ..lineTo(14.5, 10.5)
      ..moveTo(6.5, 12.5)
      ..lineTo(12.5, 12.5)
      ..moveTo(3, 20)
      ..cubicTo(-1.5, 24.5, 7.5, 24.5, 3, 20)
      ..close();
    canvas.drawPath(path, outline);
  }

  @override
  bool shouldRepaint(_Dropper old) => old.ink != ink;
}

class ColorPickerPanel extends StatefulWidget {
  const ColorPickerPanel({super.key, required this.initial, required ValueChanged<Color> this.onAdd, required VoidCallback this.onCancel, required this.onPick, required this.full})
      : onChanged = null;

  const ColorPickerPanel.live({super.key, required this.initial, required ValueChanged<Color> this.onChanged})
      : onAdd = null, onCancel = null, onPick = null, full = false;

  final ValueChanged<Color>? onChanged;
  final Color initial;
  final Future<int?> Function()? onPick;
  final bool full;
  final ValueChanged<Color>? onAdd;
  final VoidCallback? onCancel;

  @override
  State<ColorPickerPanel> createState() => _ColorPickerPanelState();
}

class _ColorPickerPanelState extends State<ColorPickerPanel> {
  late Color _color = widget.initial.withValues(alpha: 1);
  late HSVColor _hsv = HSVColor.fromColor(_color);
  late final _hex = TextEditingController(text: _hexOf(_color));

  static String _hexOf(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  @override
  void initState() {
    super.initState();
    if (widget.onAdd == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Scrollable.ensureVisible(context);
    });
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor next) => setState(() {
    _hsv = next;
    _color = next.toColor();
    _hex.text = _hexOf(_color);
    widget.onChanged?.call(_color);
  });

  void _typed(String text) {
    final digits = text.trim().replaceFirst('#', '');
    if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(digits)) return;
    _rgb(0xff000000 | int.parse(digits, radix: 16));
  }

  void _rgb(int value) => setState(() {
    _color = Color(value);
    widget.onChanged?.call(_color);
    _hsv = HSVColor.fromColor(_color);
  });

  Future<void> _pick() async {
    final value = await widget.onPick!();
    if (!mounted || value == null) return;
    _rgb(value);
    _hex.text = _hexOf(_color);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final color = _color;
    Widget knob(Color fill) => Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2),
        boxShadow: const [BoxShadow(color: Colors.black, spreadRadius: 1.5)],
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
              height: widget.onChanged == null ? 32 : 48,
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
            border: Border.all(color: t.graphite, width: 1.5),
          ),
        ),
        if (widget.onPick != null)
          IconButton(
            tooltip: 'Pick from canvas',
            onPressed: _pick,
            style: IconButton.styleFrom(fixedSize: const Size.square(48)),
            icon: CustomPaint(size: const Size.square(24), painter: _Dropper(t.ink)),
          ),
        const SizedBox(width: 8),
        Expanded(child: TextField(
          key: const ValueKey('color-picker-hex'),
          controller: _hex,
          onChanged: _typed,
          style: TextStyle(fontSize: 13, color: t.ink, fontFamily: 'monospace'),
          decoration: InputDecoration(
            isDense: widget.onChanged == null,
            labelText: 'Hex',
            filled: true,
            fillColor: t.desk,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
          ),
        )),
      ]),
      if (widget.onAdd case final add?) ...[
        const SizedBox(height: 6),
        Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          OutlinedButton(
            onPressed: widget.onCancel,
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 10),
              foregroundColor: t.ink),
            child: const Text('Cancel'),
          ),
          const SizedBox(width: 6),
          FilledButton(
            key: const ValueKey('color-picker-add'),
            onPressed: () => add(_color),
            style: FilledButton.styleFrom(minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 12)),
            child: Text(widget.full ? 'Use' : 'Add'),
          ),
        ]),
      ],
    ]);
  }
}
