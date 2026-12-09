import 'package:canvelis/theme/zoom_label.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Every readout shape from the table test in app/rust/src/readout.rs.
const _readouts = [
  '1×', '-1×', '1.1×', '-1.1×', '2×', '-2×', '12.3×', '-12.3×', '999×', '-999.9×', '1000×',
  '-1000×', '1×10³', '-1×10³', '2.5×10³', '-2.5×10³', '1×10⁴', '-1×10⁴', '1×10¹⁰⁰', '-1×10¹⁰⁰',
  '3×10⁴⁸¹⁶', '-3×10⁴⁸¹⁶',
];

final _superscript = RegExp('[⁰¹²³⁴⁵⁶⁷⁸⁹⁻]');

void main() {
  test('splits base and exponent', () {
    expect(splitZoomReadout('2.5×10³'), ('2.5×10', '3'));
    expect(splitZoomReadout('-3×10⁴⁸¹⁶'), ('-3×10', '4816'));
    expect(splitZoomReadout('-12.3×'), ('-12.3×', ''));
  });

  testWidgets('no superscript code point reaches the text engine', (tester) async {
    for (final readout in _readouts) {
      await tester.pumpWidget(MaterialApp(home: Center(child: ZoomLabel(readout))));
      for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
        final plain = rich.text.toPlainText(includeSemanticsLabels: false, includePlaceholders: false);
        expect(plain.contains(_superscript), isFalse, reason: '$readout drew "$plain"');
      }
    }
  });
}
