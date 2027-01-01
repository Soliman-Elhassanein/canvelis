import 'dart:math' as math;

import 'package:canvelis/embeds/map_control.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

double ratio(Color a, Color b) {
  final (first, second) = (a.computeLuminance(), b.computeLuminance());
  return (math.max(first, second) + .05) / (math.min(first, second) + .05);
}

void main() {
  test('branch lines stand out on every paper, light cards and their own fill', () {
    for (final (index, branch) in mapBranchColors.indexed) {
      for (final ground in [for (final (_, paper) in PaperPalette.colors) Color(paper), BrandTokens.light.sheetPlain, branch.fill]) {
        expect(ratio(branch.line, ground), greaterThanOrEqualTo(3), reason: 'branch $index on $ground');
      }
      expect(ratio(darkTextColor, branch.fill), greaterThanOrEqualTo(4.5), reason: 'heading on branch $index');
    }
  });

  testWidgets('counts and symbols are readable on every control color', (tester) async {
    for (final color in [
      for (final branch in mapBranchColors) branch.line,
      mapRootFill,
      BrandTokens.light.accent,
      BrandTokens.dark.accent,
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Row(
            children: [MapControl('Expand', color, count: 12), MapControl('Add', color, icon: Icons.add)],
          ),
        ),
      );
      final text = tester.widget<Text>(find.text('12'));
      expect(ratio(text.style!.color!, color), greaterThanOrEqualTo(4.5), reason: '12 on $color');
      expect(ratio(tester.widget<Icon>(find.byIcon(Icons.add)).color!, color), greaterThanOrEqualTo(4.5));
    }
  });
}
