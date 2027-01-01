import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'oklab.dart';
import 'palette.dart';

const _instrumentSans = 'InstrumentSans';

const quoteColor = Color(0xFF3F51B5);
final selectionColor = BrandTokens.light.selection;

Color swatchInk(Color background) => background.computeLuminance() > 0.179 ? Colors.black : Colors.white;

const highlightColor = Color(0xFFFFE27A);
const darkTextColor = Color(0xFF1B2340);
const documentLine = Color(0xFFD9D2C2);
const documentSubtleInk = Color(0xFF5B6072);
const mapRootFill = Color(0xFF2B2593);
const mapRootTint = Color(0xFFE6E4FB);
const mapShadow = Color(0x0A1B2340);
const mapBranchColors = [
  (line: Color(0xFF8E63D8), fill: Color(0xFFE9E1FC)),
  (line: Color(0xFFDD4351), fill: Color(0xFFFFD5D6)),
  (line: Color(0xFF019C5F), fill: Color(0xFFDCFAE8)),
  (line: Color(0xFFB87801), fill: Color(0xFFFDECCB)),
  (line: Color(0xFF3984DB), fill: Color(0xFFDDEBFE)),
  (line: Color(0xFFCE569C), fill: Color(0xFFFCE1F0)),
  (line: Color(0xFF00949C), fill: Color(0xFFD5F4F5)),
  (line: Color(0xFF75839B), fill: Color(0xFFE6EAF1)),
];
const lightTextColor = Color(0xFFF6F2E9);
const embedRadius = 10.0;
const pillRadius = Radius.circular(16);
const laserBeam = Color(0xFFFF1639);
const laserRim = Color(0xFFC00020);
const laserCore = Colors.white;
const recorderTrackColor = Color(0xffd9d2c2);
const recorderRecordColor = Color(0xffb3261e);
final recorderSeekColor = Color(0xff000000 | AppPalette.canvelis.light.accent);
const pdfHitColor = Color(0xFFFFD0A6);
const pdfCurrentHitColor = Color(0xFFFF9F4A);
const pdfLineColor = Color(0xFFC0392B);
const pdfNoteColor = Color(0xFFC98A00);
const pdfSelectionColor = Color(0x503F51B5);
const pageTemplateInkLight = Color(0xFF93A3BA);
const pageTemplateInkDark = Color(0xFF7F8DA6);
const pageTemplateAccentLight = Color(0xFFD57685);
const pageTemplateAccentDark = Color(0xFFE78196);
const paperShortcutInfiniteTint = Color(0xFFDFEAFF);
const paperShortcutBlankTint = Color(0xFFFAE9D8);
const paperShortcutLinedTint = Color(0xFFE9E4F9);
const paperShortcutGridTint = Color(0xFFDCEFE9);
const paperShortcutInk = Color(0xFF162C45);
const paperShortcutSubtitle = Color(0xFF435871);
const paperShortcutShadowFar = Color(0x55FFFFFF);
const paperShortcutShadowNear = Color(0x91FFFFFF);
const paperShortcutShadowDrop = Color(0x1717334C);
const paperShortcutBlankRule = Color(0xFFE8DFD2);
const paperShortcutDotRule = Color(0xFF96ABC4);
const paperShortcutGridRule = Color(0xFFB6D6CA);
const paperShortcutLinedRule = Color(0xFFC7D3EC);
const paperShortcutLinedMargin = Color(0xFFE9B0AD);
const _instrumentSerif = 'InstrumentSerif';

@immutable
class BrandTokens extends ThemeExtension<BrandTokens> {
  const BrandTokens({
    required this.ink,
    required this.ink2,
    required this.surface,
    required this.desk,
    required this.penTip,
    required this.graphite,
    required this.line,
    required this.divider,
    required this.night,
    required this.onNight,
    required this.danger,
    required this.selection,
    required this.edge,
    required this.accent,
    required this.markerText,
    required this.actionFill,
    required this.actionHover,
    required this.actionPressed,
    required this.hover,
    required this.selected,
    required this.pressed,
    required this.grip,
    required this.shadow,
  });

  final Color ink;
  final Color ink2;
  final Color surface;
  final Color desk;
  final Color penTip;
  final Color graphite;
  final Color line;
  final Color divider;
  final Color night;
  final Color onNight;
  final Color danger;
  final Color selection;
  final Color edge;
  final Color accent;
  final Color markerText;
  final Color actionFill;
  final Color actionHover;
  final Color actionPressed;
  final Color hover;
  final Color selected;
  final Color pressed;
  final Color grip;
  final Color shadow;

  Color get sheetPlain => const Color(0xFFFFFDF8);
  Color get onSheet => darkTextColor;
  Color get onInk => surface;
  Color get onDanger => swatchInk(danger);
  Color get onAccent => swatchInk(accent);
  Color get onAction => actionFill.computeLuminance() <= _whiteLabelLimit ? Colors.white : Colors.black;

  static const _whiteLabelLimit = 1.05 / 4.5 - .05;

  WidgetStateProperty<Color?> get actionOverlay => WidgetStateProperty.resolveWith((states) {
    if (states.contains(WidgetState.pressed)) return actionPressed;
    if (states.contains(WidgetState.hovered) || states.contains(WidgetState.focused)) return actionHover;
    return null;
  });

  List<BoxShadow> get pillShadows => [
    BoxShadow(color: shadow.withValues(alpha: .07), blurRadius: 16, offset: const Offset(0, 5)),
    BoxShadow(color: shadow.withValues(alpha: .086), blurRadius: 3, offset: const Offset(0, 1)),
  ];

  BoxDecoration get pillOutline => BoxDecoration(
    borderRadius: const BorderRadius.all(pillRadius),
    border: Border.all(color: selection, width: 1.6, strokeAlign: BorderSide.strokeAlignOutside),
  );

  static final light = resolve(AppPalette.canvelis, Brightness.light);
  static final dark = resolve(AppPalette.canvelis, Brightness.dark);

  static BrandTokens resolve(AppPalette palette, Brightness brightness) {
    final darkMode = brightness == Brightness.dark;
    final colors = darkMode ? palette.dark : palette.light;
    Color rgb(int value) => Color(0xff000000 | value);
    Color panel(int value) => darkMode ? limitLuminance(rgb(value), 0, .025) : limitLuminance(rgb(value), .75, 1);
    final bars = panel(colors.bars), desk = panel(colors.desk);
    final text = darkMode ? limitLuminance(rgb(colors.text), .78, 1) : limitLuminance(rgb(colors.text), 0, .037);
    Color contrast(Color color, double level, Iterable<Color> backgrounds) {
      final levels = backgrounds.map((ground) => ground.computeLuminance());
      if (darkMode) {
        final brightest = levels.reduce((a, b) => a > b ? a : b);
        return limitLuminance(color, (brightest + .05) * level - .05, 1);
      }
      final darkest = levels.reduce((a, b) => a < b ? a : b);
      return limitLuminance(color, 0, (darkest + .05) / level - .05);
    }

    final tip = contrast(rgb(colors.accent), 3, [bars]);
    final hover = mixLab(bars, tip, .07);
    final selected = mixLab(bars, tip, .14);
    final pressed = mixLab(bars, tip, .18);
    final surfaces = [bars, desk, hover, selected, pressed];
    final line = mixLab(bars, text, .12);
    final edge = darkMode
        ? limitLuminance(mixLab(bars, text, .45), .18, .22)
        : limitLuminance(mixLab(bars, text, .45), .211, .2166);
    final accent = contrast(tip, 3, surfaces);
    final preferWhite = accent.computeLuminance() <= _whiteLabelLimit + .06;
    final actionFill = preferWhite ? limitLuminance(accent, 0, _whiteLabelLimit) : accent;
    final actionEnd = preferWhite ? Colors.black : Colors.white;
    Color action(double amount) => contrast(mixLab(actionFill, actionEnd, amount), 3, [bars, desk]);
    final hint = contrast(mixLab(bars, text, .55), 4.5, [
      ...surfaces, Color.alphaBlend(bars.withValues(alpha: .95), darkMode ? Colors.white : Colors.black),
    ]);
    return BrandTokens(
      ink: text,
      ink2: contrast(mixLab(bars, text, .70), 4.5, surfaces),
      surface: bars,
      desk: desk,
      penTip: tip,
      graphite: hint,
      line: line,
      divider: mixLab(bars, text, .08),
      night: darkMode ? desk : text,
      onNight: darkMode ? text : bars,
      danger: contrast(mixLab(const Color(0xFFCE302B), text, .15), 4.5, surfaces),
      selection: limitLuminance(tip, .176, .18),
      edge: edge,
      accent: accent,
      markerText: contrast(tip, 4.5, surfaces),
      actionFill: actionFill,
      actionHover: action(.07),
      actionPressed: action(.14),
      hover: hover,
      selected: selected,
      pressed: pressed,
      grip: contrast(mixLab(bars, text, .45), 3, [bars, desk]),
      shadow: mixLab(darkMode ? desk : text, Colors.black, .5),
    );
  }

  static BrandTokens of(BuildContext context) => Theme.of(context).extension<BrandTokens>() ?? light;

  @override
  BrandTokens copyWith({
    Color? ink,
    Color? ink2,
    Color? surface,
    Color? desk,
    Color? penTip,
    Color? graphite,
    Color? line,
    Color? divider,
    Color? night,
    Color? onNight,
    Color? danger,
    Color? selection,
    Color? edge,
    Color? accent,
    Color? markerText,
    Color? actionFill,
    Color? actionHover,
    Color? actionPressed,
    Color? hover,
    Color? selected,
    Color? pressed,
    Color? grip,
    Color? shadow,
  }) =>
      BrandTokens(
        ink: ink ?? this.ink,
        ink2: ink2 ?? this.ink2,
        surface: surface ?? this.surface,
        desk: desk ?? this.desk,
        penTip: penTip ?? this.penTip,
        graphite: graphite ?? this.graphite,
        line: line ?? this.line,
        divider: divider ?? this.divider,
        night: night ?? this.night,
        onNight: onNight ?? this.onNight,
        danger: danger ?? this.danger,
        selection: selection ?? this.selection,
        edge: edge ?? this.edge,
        accent: accent ?? this.accent,
        markerText: markerText ?? this.markerText,
        actionFill: actionFill ?? this.actionFill,
        actionHover: actionHover ?? this.actionHover,
        actionPressed: actionPressed ?? this.actionPressed,
        hover: hover ?? this.hover,
        selected: selected ?? this.selected,
        pressed: pressed ?? this.pressed,
        grip: grip ?? this.grip,
        shadow: shadow ?? this.shadow,
      );

  @override
  BrandTokens lerp(covariant BrandTokens? other, double t) {
    if (other == null) return this;
    return BrandTokens(
      ink: mixLab(ink, other.ink, t),
      ink2: mixLab(ink2, other.ink2, t),
      surface: mixLab(surface, other.surface, t),
      desk: mixLab(desk, other.desk, t),
      penTip: mixLab(penTip, other.penTip, t),
      graphite: mixLab(graphite, other.graphite, t),
      line: mixLab(line, other.line, t),
      divider: mixLab(divider, other.divider, t),
      night: mixLab(night, other.night, t),
      onNight: mixLab(onNight, other.onNight, t),
      danger: mixLab(danger, other.danger, t),
      selection: mixLab(selection, other.selection, t),
      edge: mixLab(edge, other.edge, t),
      accent: mixLab(accent, other.accent, t),
      markerText: mixLab(markerText, other.markerText, t),
      actionFill: mixLab(actionFill, other.actionFill, t),
      actionHover: mixLab(actionHover, other.actionHover, t),
      actionPressed: mixLab(actionPressed, other.actionPressed, t),
      hover: mixLab(hover, other.hover, t),
      selected: mixLab(selected, other.selected, t),
      pressed: mixLab(pressed, other.pressed, t),
      grip: mixLab(grip, other.grip, t),
      shadow: mixLab(shadow, other.shadow, t),
    );
  }
}

abstract final class CanvelisTheme {
  static Map<ShortcutActivator, VoidCallback> recovery(VoidCallback restore) => {
    const SingleActivator(LogicalKeyboardKey.digit0, control: true, shift: true): restore,
    const SingleActivator(LogicalKeyboardKey.digit0, meta: true, shift: true): restore,
  };

  static ThemeData forPalette(AppPalette palette, Brightness brightness) =>
      _build(BrandTokens.resolve(palette, brightness), brightness);

  static ThemeData light() => _build(BrandTokens.light, Brightness.light);

  static ThemeData dark() => _build(BrandTokens.dark, Brightness.dark);

  static ThemeData _build(BrandTokens t, Brightness brightness) {
    final scheme = ColorScheme(
      brightness: brightness,
      primary: t.accent,
      onPrimary: t.onAccent,
      primaryContainer: t.selected,
      onPrimaryContainer: t.ink,
      secondary: t.ink2,
      onSecondary: t.onInk,
      secondaryContainer: t.desk,
      onSecondaryContainer: t.ink,
      tertiary: t.accent,
      onTertiary: t.onAccent,
      error: t.danger,
      onError: t.onDanger,
      surface: t.surface,
      onSurface: t.ink,
      onSurfaceVariant: t.graphite,
      surfaceContainerLowest: t.surface,
      surfaceContainerLow: t.surface,
      surfaceContainer: t.surface,
      surfaceContainerHigh: t.surface,
      surfaceContainerHighest: t.desk,
      outline: t.edge,
      outlineVariant: t.line,
      inverseSurface: t.ink,
      onInverseSurface: t.onInk,
      shadow: t.shadow,
      scrim: t.shadow,
      surfaceTint: const Color(0x00000000),
    );
    final base = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: _instrumentSans,
      visualDensity: VisualDensity.standard,
      scaffoldBackgroundColor: t.desk,
      dividerColor: t.divider,
      hoverColor: t.hover,
      highlightColor: t.pressed,
      focusColor: t.selected,
      disabledColor: t.graphite,
      shadowColor: t.shadow,
      extensions: [t],
    );
    TextStyle? serif(TextStyle? s) =>
        s?.copyWith(fontFamily: _instrumentSerif, fontWeight: FontWeight.w400, letterSpacing: -0.2);
    final text = base.textTheme;
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(14));
    WidgetStateProperty<BorderSide?> focusSide(Color color, {BorderSide? idle}) =>
        WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.focused) ? BorderSide(color: color, width: 2) : idle);
    bool activeIcon(Set<WidgetState> states) =>
        !states.contains(WidgetState.disabled) &&
        (states.contains(WidgetState.selected) || states.contains(WidgetState.focused));
    final tint = WidgetStateProperty.resolveWith<Color?>((states) {
      if (states.contains(WidgetState.pressed)) return t.pressed;
      if (states.contains(WidgetState.hovered)) return t.hover;
      return null;
    });
    return base.copyWith(
      textSelectionTheme: TextSelectionThemeData(selectionHandleColor: t.accent, cursorColor: t.accent),
      sliderTheme: SliderThemeData(activeTrackColor: t.ink, thumbColor: t.ink, inactiveTrackColor: t.edge),
      textTheme: text.copyWith(
        displayLarge: serif(text.displayLarge),
        displayMedium: serif(text.displayMedium),
        displaySmall: serif(text.displaySmall),
        headlineLarge: serif(text.headlineLarge),
        headlineMedium: serif(text.headlineMedium),
        headlineSmall: serif(text.headlineSmall),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: t.desk,
        foregroundColor: t.ink,
        surfaceTintColor: const Color(0x00000000),
        elevation: 0,
        titleTextStyle: TextStyle(fontFamily: _instrumentSerif, fontSize: 26, color: t.ink),
      ),
      filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(
        backgroundColor: t.actionFill,
        foregroundColor: t.onAction,
        shape: shape,
        minimumSize: const Size(48, 48),
        textStyle: const TextStyle(fontFamily: _instrumentSans, fontWeight: FontWeight.w600),
      ).copyWith(overlayColor: t.actionOverlay, side: focusSide(t.onAction))),
      outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(
        foregroundColor: t.ink,
        shape: shape,
        minimumSize: const Size(48, 48),
      ).copyWith(overlayColor: tint, side: focusSide(t.accent, idle: BorderSide(color: t.edge)))),
      textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(
        foregroundColor: t.ink,
        minimumSize: const Size(48, 48),
      ).copyWith(overlayColor: tint, side: focusSide(t.accent))),
      iconButtonTheme: IconButtonThemeData(style: ButtonStyle(
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(11))),
        minimumSize: const WidgetStatePropertyAll(Size(48, 48)),
        backgroundColor: WidgetStateProperty.resolveWith((states) => activeIcon(states) ? t.selected : null),
        foregroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.disabled) ? null : activeIcon(states) ? t.actionFill : t.ink),
        overlayColor: WidgetStateProperty.resolveWith((states) => activeIcon(states) ? Colors.transparent : tint.resolve(states)),
      )),
      dialogTheme: DialogThemeData(
        backgroundColor: t.surface,
        surfaceTintColor: const Color(0x00000000),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: t.surface,
        surfaceTintColor: const Color(0x00000000),
        showDragHandle: true,
        dragHandleColor: t.grip,
      ),
      menuButtonTheme: MenuButtonThemeData(style: MenuItemButton.styleFrom(
        minimumSize: const Size(112, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        textStyle: const TextStyle(fontSize: 13, fontFamily: _instrumentSans),
      )),
      menuTheme: const MenuThemeData(style: MenuStyle(
        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 3)),
      )),
      popupMenuTheme: PopupMenuThemeData(
        menuPadding: const EdgeInsets.symmetric(vertical: 3),
        labelTextStyle: WidgetStateProperty.resolveWith((states) => TextStyle(
          fontSize: 13, fontFamily: _instrumentSans,
          color: states.contains(WidgetState.disabled) ? t.graphite : t.ink,
        )),
        color: t.surface,
        surfaceTintColor: const Color(0x00000000),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: t.edge),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        hintStyle: TextStyle(color: t.graphite),
        filled: true,
        fillColor: t.desk,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: t.edge)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: t.edge)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: t.accent, width: 1.6)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? t.onAction : t.graphite),
        trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? t.actionFill : t.line),
        trackOutlineColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? Colors.transparent : t.edge),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(color: t.ink, borderRadius: BorderRadius.circular(8)),
        textStyle: TextStyle(color: t.onInk, fontSize: 12, fontFamily: _instrumentSans),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: t.accent),
      dividerTheme: DividerThemeData(color: t.divider, space: 1, thickness: 1),
    );
  }
}

class FocusRing extends StatelessWidget {
  const FocusRing({super.key, required this.child, this.color});

  final Widget child;
  final Color? color;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(8),
      border: Focus.of(context).hasFocus ? Border.all(color: color ?? BrandTokens.of(context).accent, width: 2) : null,
    ),
    child: child,
  );
}

class MenuChoice extends StatelessWidget {
  const MenuChoice({super.key, required this.selected, required this.child, this.enabled = true});

  final bool selected;
  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Semantics(
      selected: selected,
      child: Container(
        alignment: AlignmentDirectional.centerStart,
        constraints: const BoxConstraints(minHeight: 28),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: selected ? t.selected : null,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: selected ? t.accent : Colors.transparent),
        ),
        child: DefaultTextStyle.merge(
          style: TextStyle(
            fontSize: 13,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: enabled ? t.ink : t.graphite,
          ),
          child: child,
        ),
      ),
    );
  }
}

class PopoverCard extends StatelessWidget {
  const PopoverCard({super.key, this.clipBehavior = Clip.none, required this.child});

  final Clip clipBehavior;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      clipBehavior: clipBehavior,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.edge)),
      child: child,
    );
  }
}
