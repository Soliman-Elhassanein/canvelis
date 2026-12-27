import 'dart:io';
import 'dart:math' as math;

import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _allowed = {
  'lib/theme/brand.dart',
  'lib/settings.dart',
  'lib/screens/cover_painter.dart',
  'lib/canvas/render/paper_painter.dart',
};

double _luminance(Color c) {
  double channel(double v) => v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b);
}

double contrast(Color a, Color b) {
  final la = _luminance(a), lb = _luminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

void main() {
  test('no color literals outside the brand tokens and user content colors', () {
    final offenders = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll('\\', '/');
      if (_allowed.contains(path) || path.startsWith('lib/src/rust/')) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].contains('Color(0x')) offenders.add('$path:${i + 1}');
      }
    }
    expect(offenders, isEmpty, reason: 'Use BrandTokens instead of color literals:\n${offenders.join('\n')}');
  });

  for (final (name, t) in [('light', BrandTokens.light), ('dark', BrandTokens.dark)]) {
    group('$name theme contrast (WCAG 2.2 AA)', () {
      final body = <String, (Color, Color)>{
        'ink on surface': (t.ink, t.surface),
        'ink on desk': (t.ink, t.desk),
        'graphite on surface': (t.graphite, t.surface),
        'graphite on desk': (t.graphite, t.desk),
        'onInk on ink': (t.onInk, t.ink),
        'onInk on ink2': (t.onInk, t.ink2),
        'onSheet on sheetPlain': (t.onSheet, t.sheetPlain),
        'onNight on night': (t.onNight, t.night),
        'danger on surface': (t.danger, t.surface),
        'onDanger on danger': (t.onDanger, t.danger),
      };
      final large = <String, (Color, Color)>{
        'onPenTip on penTip': (t.onPenTip, t.penTip),
        'penTip on surface': (t.penTip, t.surface),
        'penTip on sheetPlain': (t.penTip, t.sheetPlain),
        'penTip on ink': (t.penTip, t.ink),
        'penTip on night': (t.penTip, t.night),
      };
      for (final MapEntry(key: label, value: (fg, bg)) in body.entries) {
        test('$label >= 4.5:1', () => expect(contrast(fg, bg), greaterThanOrEqualTo(4.5)));
      }
      for (final MapEntry(key: label, value: (fg, bg)) in large.entries) {
        test('$label >= 3:1', () => expect(contrast(fg, bg), greaterThanOrEqualTo(3.0)));
      }
    });
  }

  for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
    for (final (name, build, t) in [
      ('light', CanvelisTheme.light, BrandTokens.light),
      ('dark', CanvelisTheme.dark, BrandTokens.dark),
    ]) {
      test('$name theme defaults on ${platform.name}', () {
        debugDefaultTargetPlatformOverride = platform;
        try {
          final theme = build();
          expect(theme.visualDensity, VisualDensity.standard);
          final iconStyle = theme.iconButtonTheme.style!;
          expect(iconStyle.minimumSize!.resolve(const {}), const Size(48, 48));
          expect(iconStyle.foregroundColor!.resolve(const {}), t.ink);
          expect(theme.dialogTheme.backgroundColor, t.surface);
          expect(theme.dialogTheme.surfaceTintColor, Colors.transparent);
          expect(theme.popupMenuTheme.color, t.surface);
          expect(theme.popupMenuTheme.surfaceTintColor, Colors.transparent);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }
  }
}
