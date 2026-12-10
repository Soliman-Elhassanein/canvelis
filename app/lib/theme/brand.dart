import 'package:flutter/material.dart';

const _instrumentSans = 'InstrumentSans';

/// The selection outline, box and handles. It's drawn on paper, which doesn't change with the
/// theme, so it's the same in light and dark.
const selectionColor = Color(0xFF3F51B5);
const _instrumentSerif = 'InstrumentSerif';

/// The Canvelis brand colors. Screens read them through [BrandTokens.of]; user content colors
/// (pens, paper, covers) live in `settings.dart` and the painters instead.
@immutable
class BrandTokens extends ThemeExtension<BrandTokens> {
  const BrandTokens({
    required this.ink,
    required this.onInk,
    required this.ink2,
    required this.surface,
    required this.desk,
    required this.sheetPlain,
    required this.onSheet,
    required this.penTip,
    required this.onPenTip,
    required this.graphite,
    required this.line,
    required this.night,
    required this.onNight,
    required this.danger,
    required this.onDanger,
    required this.dock,
    required this.dockTool,
    required this.dockToolEdge,
    required this.dockChip,
  });

  /// Main text and main buttons.
  final Color ink;

  /// Text and icons on an [ink] fill.
  final Color onInk;

  /// The second half of split buttons.
  final Color ink2;

  /// Panels, sheets of UI, the dock and the inspector.
  final Color surface;

  /// Behind sheets on the Desk and the canvas.
  final Color desk;

  /// A sheet with no preview yet. Paper stays light in both themes.
  final Color sheetPlain;

  /// Text drawn on [sheetPlain].
  final Color onSheet;

  /// "You are here" only: the active tool, the zoom marker, the selected ring item, the logo dot.
  final Color penTip;

  /// Text and icons on a [penTip] fill.
  final Color onPenTip;

  /// Quiet text.
  final Color graphite;

  /// Dividers and outlines.
  final Color line;

  /// The first-run background, the same in both themes.
  final Color night;

  /// Text on [night].
  final Color onNight;

  /// Destructive actions, always shown with an icon and a word.
  final Color danger;

  /// Text and icons on a [danger] fill.
  final Color onDanger;

  /// The drawing dock behind the tools; near-black in the dark theme so the white tools stand out.
  final Color dock;

  /// The fill of a tool drawn in the dock.
  final Color dockTool;

  /// The outline of a tool drawn in the dock.
  final Color dockToolEdge;

  /// The circle under the Eraser or Select tool while it is in use.
  final Color dockChip;

  static const light = BrandTokens(
    ink: Color(0xFF1B2340),
    onInk: Color(0xFFF6F2E9),
    ink2: Color(0xFF2C3760),
    surface: Color(0xFFF6F2E9),
    desk: Color(0xFFE9E4D8),
    sheetPlain: Color(0xFFFFFDF8),
    onSheet: Color(0xFF1B2340),
    penTip: Color(0xFFE4532F),
    onPenTip: Color(0xFFFFFFFF),
    graphite: Color(0xFF5B6072),
    line: Color(0xFFD9D2C2),
    night: Color(0xFF121318),
    onNight: Color(0xFFF6F2E9),
    danger: Color(0xFFB3261E),
    onDanger: Color(0xFFFFFFFF),
    dock: Color(0xFFF6F2E9),
    dockTool: Color(0xFFFFFFFF),
    dockToolEdge: Color(0xFF111111),
    dockChip: Color(0xFF5B6072),
  );

  static const dark = BrandTokens(
    ink: Color(0xFFF6F2E9),
    onInk: Color(0xFF121318),
    ink2: Color(0xFFD9D2C2),
    surface: Color(0xFF1C1E26),
    desk: Color(0xFF121318),
    sheetPlain: Color(0xFFFFFDF8),
    onSheet: Color(0xFF1B2340),
    penTip: Color(0xFFE4532F),
    onPenTip: Color(0xFFFFFFFF),
    graphite: Color(0xFFA9ADBA),
    line: Color(0xFF2E313B),
    night: Color(0xFF121318),
    onNight: Color(0xFFF6F2E9),
    danger: Color(0xFFF2B8B5),
    onDanger: Color(0xFF601410),
    dock: Color(0xFF0B0C10),
    dockTool: Color(0xFFFFFFFF),
    dockToolEdge: Color(0xFF111111),
    dockChip: Color(0xFFD9D4C7),
  );

  static BrandTokens of(BuildContext context) =>
      Theme.of(context).extension<BrandTokens>() ?? light;

  @override
  BrandTokens copyWith({
    Color? ink,
    Color? onInk,
    Color? ink2,
    Color? surface,
    Color? desk,
    Color? sheetPlain,
    Color? onSheet,
    Color? penTip,
    Color? onPenTip,
    Color? graphite,
    Color? line,
    Color? night,
    Color? onNight,
    Color? danger,
    Color? onDanger,
    Color? dock,
    Color? dockTool,
    Color? dockToolEdge,
    Color? dockChip,
  }) =>
      BrandTokens(
        ink: ink ?? this.ink,
        onInk: onInk ?? this.onInk,
        ink2: ink2 ?? this.ink2,
        surface: surface ?? this.surface,
        desk: desk ?? this.desk,
        sheetPlain: sheetPlain ?? this.sheetPlain,
        onSheet: onSheet ?? this.onSheet,
        penTip: penTip ?? this.penTip,
        onPenTip: onPenTip ?? this.onPenTip,
        graphite: graphite ?? this.graphite,
        line: line ?? this.line,
        night: night ?? this.night,
        onNight: onNight ?? this.onNight,
        danger: danger ?? this.danger,
        onDanger: onDanger ?? this.onDanger,
        dock: dock ?? this.dock,
        dockTool: dockTool ?? this.dockTool,
        dockToolEdge: dockToolEdge ?? this.dockToolEdge,
        dockChip: dockChip ?? this.dockChip,
      );

  @override
  BrandTokens lerp(covariant BrandTokens? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t)!;
    return BrandTokens(
      ink: mix(ink, other.ink),
      onInk: mix(onInk, other.onInk),
      ink2: mix(ink2, other.ink2),
      surface: mix(surface, other.surface),
      desk: mix(desk, other.desk),
      sheetPlain: mix(sheetPlain, other.sheetPlain),
      onSheet: mix(onSheet, other.onSheet),
      penTip: mix(penTip, other.penTip),
      onPenTip: mix(onPenTip, other.onPenTip),
      graphite: mix(graphite, other.graphite),
      line: mix(line, other.line),
      night: mix(night, other.night),
      onNight: mix(onNight, other.onNight),
      danger: mix(danger, other.danger),
      onDanger: mix(onDanger, other.onDanger),
      dock: mix(dock, other.dock),
      dockTool: mix(dockTool, other.dockTool),
      dockToolEdge: mix(dockToolEdge, other.dockToolEdge),
      dockChip: mix(dockChip, other.dockChip),
    );
  }
}

/// Builds the app's light and dark [ThemeData] from [BrandTokens].
abstract final class CanvelisTheme {
  static ThemeData light() => _build(BrandTokens.light, Brightness.light);

  static ThemeData dark() => _build(BrandTokens.dark, Brightness.dark);

  static ThemeData _build(BrandTokens t, Brightness brightness) {
    final scheme = ColorScheme(
      brightness: brightness,
      primary: t.ink,
      onPrimary: t.onInk,
      primaryContainer: t.desk,
      onPrimaryContainer: t.ink,
      secondary: t.ink2,
      onSecondary: t.onInk,
      secondaryContainer: t.desk,
      onSecondaryContainer: t.ink,
      tertiary: t.penTip,
      onTertiary: t.onPenTip,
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
      outline: t.line,
      outlineVariant: t.line,
      inverseSurface: t.ink,
      onInverseSurface: t.onInk,
      shadow: const Color(0xFF000000),
      scrim: const Color(0xFF000000),
      surfaceTint: const Color(0x00000000),
    );
    final base = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: _instrumentSans,
      visualDensity: VisualDensity.standard,
      scaffoldBackgroundColor: t.desk,
      dividerColor: t.line,
      extensions: [t],
    );
    TextStyle? serif(TextStyle? s) =>
        s?.copyWith(fontFamily: _instrumentSerif, fontWeight: FontWeight.w400, letterSpacing: -0.2);
    final text = base.textTheme;
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(14));
    return base.copyWith(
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
        backgroundColor: t.ink,
        foregroundColor: t.onInk,
        shape: shape,
        minimumSize: const Size(48, 48),
        textStyle: const TextStyle(fontFamily: _instrumentSans, fontWeight: FontWeight.w600),
      )),
      outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(
        foregroundColor: t.ink,
        side: BorderSide(color: t.line),
        shape: shape,
        minimumSize: const Size(48, 48),
      )),
      textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(
        foregroundColor: t.ink,
        minimumSize: const Size(48, 48),
      )),
      iconButtonTheme: IconButtonThemeData(style: IconButton.styleFrom(
        foregroundColor: t.ink,
        minimumSize: const Size(48, 48),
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
        dragHandleColor: t.line,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: t.surface,
        surfaceTintColor: const Color(0x00000000),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: t.line),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: brightness == Brightness.light ? t.sheetPlain : t.desk,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: t.line)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: t.line)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: t.ink, width: 1.6)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? t.onInk : t.graphite),
        trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? t.ink : t.line),
        trackOutlineColor: WidgetStateProperty.all(const Color(0x00000000)),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(color: t.ink, borderRadius: BorderRadius.circular(8)),
        textStyle: TextStyle(color: t.onInk, fontSize: 12, fontFamily: _instrumentSans),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: t.ink,
        contentTextStyle: TextStyle(color: t.onInk, fontFamily: _instrumentSans),
        actionTextColor: t.onInk,
        behavior: SnackBarBehavior.floating,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: t.ink),
      dividerTheme: DividerThemeData(color: t.line, space: 1, thickness: 1),
    );
  }
}
