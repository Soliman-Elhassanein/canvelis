import 'package:flutter/widgets.dart';

const _superscripts = '⁰¹²³⁴⁵⁶⁷⁸⁹⁻';
const _plain = '0123456789-';

(String, String) splitZoomReadout(String readout) {
  final runes = readout.runes.toList();
  final start = runes.indexWhere((r) => _superscripts.contains(String.fromCharCode(r)));
  if (start < 0) return (readout, '');
  final base = String.fromCharCodes(runes.sublist(0, start));
  final exponent = runes.sublist(start).map((r) {
    final i = _superscripts.indexOf(String.fromCharCode(r));
    return i < 0 ? String.fromCharCode(r) : _plain[i];
  }).join();
  return (base, exponent);
}

class ZoomLabel extends StatelessWidget {
  const ZoomLabel(this.readout, {super.key, this.style});

  final String readout;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final base = DefaultTextStyle.of(context).style.merge(style).copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final (text, exponent) = splitZoomReadout(readout);
    if (exponent.isEmpty) return Text(text, style: base, semanticsLabel: readout);
    final size = base.fontSize ?? 14;
    return Text.rich(
      TextSpan(style: base, children: [
        TextSpan(text: text),
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: Transform.translate(
            offset: Offset(0, -size * 0.38),
            child: Text(exponent, style: base.copyWith(fontSize: size * 0.62)),
          ),
        ),
      ]),
      semanticsLabel: '$text to the power $exponent',
    );
  }
}
