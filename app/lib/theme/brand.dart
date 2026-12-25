import 'package:flutter/material.dart';

const _instrumentSans = 'InstrumentSans';

const selectionColor = Color(0xFF3F51B5);
const highlightColor = Color(0xFFFFE27A);
const darkTextColor = Color(0xFF1B2340);
const lightTextColor = Color(0xFFF6F2E9);
const embedRadius = 10.0;
const embedShadows = [
  BoxShadow(color: Color(0x33000000), blurRadius: 2, offset: Offset(0, 1)),
  BoxShadow(color: Color(0x2E000000), blurRadius: 22, offset: Offset(0, 8)),
  BoxShadow(color: Color(0x1FFFFFFF), spreadRadius: 1),
];
const pdfHitColor = Color(0xFFFFD0A6);
const pdfCurrentHitColor = Color(0xFFFF9F4A);
const pdfLineColor = Color(0xFFC0392B);
const pdfNoteColor = Color(0xFFC98A00);
const pdfSelectionColor = Color(0x503F51B5);
const _instrumentSerif = 'InstrumentSerif';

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

  final Color ink;

  final Color onInk;

  final Color ink2;

  final Color surface;

  final Color desk;

  final Color sheetPlain;

  final Color onSheet;

  final Color penTip;

  final Color onPenTip;

  final Color graphite;

  final Color line;

  final Color night;

  final Color onNight;

  final Color danger;

  final Color onDanger;

  final Color dock;

  final Color dockTool;

  final Color dockToolEdge;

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
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.line)),
      child: child,
    );
  }
}
