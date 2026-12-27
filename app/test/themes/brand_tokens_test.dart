import 'dart:io';
import 'dart:math' as math;

import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/oklab.dart';
import 'package:canvelis/theme/palette.dart';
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
  double channel(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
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

  testWidgets('both embed handles use selection with 3 to 1 contrast on their own surface', (tester) async {
    for (final mode in Brightness.values) {
      final theme = CanvelisTheme.forPalette(AppPalette.canvelis, mode);
      final t = theme.extension<BrandTokens>()!;
      await tester.pumpWidget(MaterialApp(theme: theme, themeAnimationDuration: Duration.zero,
        home: Row(children: [
          for (final corner in EmbedCorner.values)
            EmbedCornerMark(corner, name: 'picture', onDown: (_) {}, onMove: (_) {}, onEnd: (_) {}, onStep: (_) {}),
        ]),
      ));
      final handles = find.descendant(of: find.byType(EmbedCornerMark), matching: find.byType(Container));
      final boxes = tester.widgetList<Container>(handles).map((c) => c.decoration).whereType<BoxDecoration>();
      final marks = [tester.widget<Icon>(find.byIcon(Icons.open_in_full)).color, boxes.singleWhere((b) => b.border != null).border!.bottom.color];
      expect(marks, [t.selection, t.selection]);
      final surfaces = boxes.map((box) => box.color).nonNulls;
      expect(surfaces, [t.surface, t.surface]);
      for (final surface in surfaces) {
        expect(contrast(t.selection, surface), greaterThanOrEqualTo(3));
      }
    }
  });

  test('OKLab mixes linear light before applying the display transfer curve', () {
    expect(mixLab(Colors.black, Colors.white, .5), const Color(0xff636363));
    expect(mixLab(const Color(0xffff0000), const Color(0xff0000ff), .5), const Color(0xff8c53a2));
  });

  test('presets share action colours across buttons and active switches while retaining accent focus', () {
    for (final palette in AppPalette.presets) {
      for (final mode in Brightness.values) {
        final theme = CanvelisTheme.forPalette(palette, mode);
        final tokens = theme.extension<BrandTokens>()!;
        final button = theme.filledButtonTheme.style!;
        expect(button.backgroundColor!.resolve({}), tokens.actionFill);
        expect(button.foregroundColor!.resolve({}), tokens.onAction);
        expect(button.overlayColor!.resolve({WidgetState.hovered}), tokens.actionHover);
        expect(button.overlayColor!.resolve({WidgetState.pressed}), tokens.actionPressed);
        expect(theme.switchTheme.trackColor!.resolve({WidgetState.selected}), tokens.actionFill);
        expect(theme.switchTheme.thumbColor!.resolve({WidgetState.selected}), tokens.onAction);
        final icon = theme.iconButtonTheme.style!;
        for (final state in [WidgetState.focused, WidgetState.selected]) {
          expect(icon.shape!.resolve({state}), isA<RoundedRectangleBorder>());
          expect(icon.backgroundColor!.resolve({state}), tokens.selected);
          expect(icon.foregroundColor!.resolve({state}), tokens.actionFill);
          expect(icon.side?.resolve({state}), isNull);
        }
        expect(theme.inputDecorationTheme.focusedBorder!.borderSide.color, tokens.accent);
      }
    }
  });

  test('near-white-label accents darken only the action fill', () {
    for (final accent in [0xe4532f, 0x548263, 0xa45c39, 0x808080, 0xffe364]) {
      final palette = AppPalette('Custom', AppPalette.canvelis.light, AppPalette.canvelis.dark.copyWith(bars: 0, desk: 0, accent: accent));
      final t = BrandTokens.resolve(palette, Brightness.dark);
      expect(t.accent, Color(0xff000000 | accent));
      expect(t.onAction, accent == 0xffe364 ? Colors.black : Colors.white);
      expect(contrast(t.actionFill, t.onAction), greaterThanOrEqualTo(4.5));
      if (accent == 0xffe364 || accent == 0xa45c39) expect(t.actionFill, t.accent);
    }
  });

  test('Cupertino text handles use the chosen accent in both modes', () {
    for (final mode in Brightness.values) {
      final theme = CanvelisTheme.forPalette(AppPalette.presets.firstWhere((palette) => palette.name == 'Arctic'), mode);
      expect(MaterialBasedCupertinoThemeData(materialTheme: theme).selectionHandleColor, theme.colorScheme.primary);
    }
  });

  test('WCAG 2.2 AA contrast on the final background', () {
    final failures = <String>[];
    final random = math.Random(141);
    int rgb() => random.nextInt(1 << 24);
    ThemeColors sample() => (bars: rgb(), desk: rgb(), text: rgb(), accent: rgb());
    const flat = (bars: 0x888888, desk: 0x888888, text: 0x888888, accent: 0x888888);
    for (final palette in [
      ...AppPalette.presets,
      for (var i = 0; i < 400; i++) AppPalette('Set $i', sample(), sample()),
      const AppPalette('Flat', flat, flat),
      for (final accent in [0, 0xffffff, 0xffff00, 0x777777, 0xff00ff, 0x0000ff])
        AppPalette('Custom $accent', AppPalette.canvelis.light.copyWith(accent: accent),
            AppPalette.canvelis.dark.copyWith(accent: accent)),
      AppPalette('Dark bars', AppPalette.canvelis.light.copyWith(bars: 0), AppPalette.canvelis.dark),
    ]) {
      for (final brightness in Brightness.values) {
        final name = '${palette.name} ${brightness.name}';
        final theme = CanvelisTheme.forPalette(palette, brightness);
        final t = theme.extension<BrandTokens>()!;
        final field = theme.inputDecorationTheme.fillColor!;
        final edge = theme.colorScheme.outline;
        final opposite = brightness == Brightness.light ? Colors.black : Colors.white;
        Color panel(double opacity) => Color.alphaBlend(t.surface.withValues(alpha: opacity), opposite);
        final pairs = <(String, Color, Color, double)>[
          for (final ground in [t.surface, t.desk, t.hover, t.selected, t.pressed]) ...[
            ('Text', t.ink, ground, 4.5),
            ('Secondary', t.ink2, ground, 4.5),
            ('Muted', t.graphite, ground, 4.5),
            ('Danger', t.danger, ground, 4.5),
            ('Accent label', t.markerText, ground, 4.5),
            ('Focus and selected outline', t.accent, ground, 3),
          ],
          for (final ground in [t.actionFill, t.actionHover, t.actionPressed]) ...[
            ('Button label', t.onAction, ground, 4.5),
            ('Button boundary on desk', ground, t.desk, 3),
            ('Button boundary on bars', ground, t.surface, 3),
          ],
          ('Grip', t.grip, t.surface, 3),
          ('Grip backing', t.grip, t.desk, 3),
          for (final (place, ground) in [('surface', t.surface), ('desk', t.desk), ('field', field)]) ...[
            ('PDF, web, visual prompt, dialogs and More text on $place', t.ink, ground, 4.5),
            ('PDF notes, mark details, visual counter and hints on $place', t.graphite, ground, 4.5),
            ('Visual errors, settings and trash on $place', t.danger, ground, 4.5),
            ('Controls and PDF popup boundary on $place', edge, ground, 3),
            ('Keyboard focus on $place', t.ink, ground, 3),
          ],
          for (final (place, ground) in [('surface', t.surface), ('desk', t.desk)]) ...[
            ('Selection on $place', t.selection, ground, 3),
            ('Embed focus on $place', t.markerText, ground, 3),
          ],
          ('Primary actions, messages and tooltips', t.onInk, t.ink, 4.5),
          ('Secondary action', t.onInk, t.ink2, 4.5),
          ('Danger action', t.onDanger, t.danger, 4.5),
          ('Desk sheet preview', t.onSheet, t.sheetPlain, 4.5),
          ('Welcome', t.onNight, t.night, 4.5),
          ('Welcome subtitle', t.onNight.withValues(alpha: .75), t.night, 4.5),
          ('Desk selection count', t.onInk.withValues(alpha: .9), t.ink, 4.5),
          ('Compact tools and width', t.ink, t.surface, 4.5),
          ('Header', t.ink, panel(.96), 4.5),
          ('Minimap', t.ink, panel(.92), 4.5),
          ('Gauge page labels', t.graphite, panel(.95), 4.5),
          ('Gauge number', t.onAccent, t.accent, 4.5),
          ('Gauge outlined number', t.markerText, t.surface, 4.5),
          ('Gauge tick', t.graphite, panel(.95), 3),
          ('Switch off boundary', theme.switchTheme.trackOutlineColor!.resolve({})!, t.surface, 3),
          ('Switch off thumb', t.graphite, t.line, 3),
          ('Slider tracks', t.ink, edge, 3),
          ('Dock tool', t.ink, t.surface, 3),
          ('Active tool', t.accent, t.surface, 3),
          ('Active tool rim', t.accent, t.selected, 3),
          ('PDF, web, pin icons and drop label', Colors.white, t.selection, 4.5),
          ('Highlight note icon', swatchInk(t.penTip), t.penTip, 4.5),
          ('Focus on backing', t.markerText, swatchInk(t.markerText), 3),
          ('Input border', theme.inputDecorationTheme.enabledBorder!.borderSide.color, field, 3),
          ('Input focus', theme.inputDecorationTheme.focusedBorder!.borderSide.color, field, 3),
          ('App size track', theme.sliderTheme.inactiveTrackColor!, t.desk, 3),
          ('PDF search result label', t.graphite, t.surface, 4.5),
          ('Website permission prompt', t.ink, t.surface, 4.5),
          ('Website warning', t.ink, t.desk, 4.5),
          ('PDF current contents and command check', t.ink, t.desk, 3),
          ('PDF segments and Settings selection', t.onInk, t.ink, 4.5),
          ('Welcome failure', t.onNight, Color.alphaBlend(t.onNight.withValues(alpha: .08), t.night), 4.5),
          for (final ground in [Colors.white, Colors.black, Colors.grey.shade400, t.desk, t.selection])
            ('Swatch check on $ground', swatchInk(ground), ground, 3),
          ('Selection on black', t.selection, Colors.black, 3),
          ('Current PDF match box', darkTextColor, pdfCurrentHitColor, 3),
          ('Saving progress', t.onInk, Color.alphaBlend(t.onInk.withValues(alpha: .25), t.ink), 3),
          for (final (label, ground) in [('surface', BrandTokens.light.surface), ('sheet', t.sheetPlain), ('ink', BrandTokens.light.ink), ('night', t.night)])
            ('Logo on $label', BrandTokens.light.penTip, ground, 3),
        ];
        for (final (label, foreground, background, minimum) in pairs) {
          final value = contrast(Color.alphaBlend(foreground, background), background);
          if (value < minimum) failures.add('$name $label = $value, needs $minimum');
        }
      }
    }
    expect(failures, isEmpty);
  });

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
