import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../export/save_target.dart';
import '../settings.dart';
import '../theme/brand.dart';
import '../theme/palette.dart';
import 'color_picker_panel.dart' show ColorPickerPanel;

enum _Action { import, export, remove, restore }

class Themes extends StatelessWidget {
  const Themes({super.key, required this.settings, required this.save, required this.onError});

  final DeviceSettings settings;
  final ValueChanged<DeviceSettings> save;
  final ValueChanged<String> onError;

  ThemeLibrary get library => settings.themes;

  Future<void> _customize(BuildContext context) async {
    final draft = await showDialog<AppPalette>(
      context: context,
      builder: (context) => _ThemeEditor(library.current, Theme.of(context).brightness),
    );
    if (context.mounted && draft != null) save(settings.copyWith(themes: library.customize(draft)));
  }

  static const _json = XTypeGroup(
    label: 'Canvelis theme', extensions: ['json'], mimeTypes: ['application/json'], uniformTypeIdentifiers: ['public.json'],
  );

  Future<void> _export() async {
    const name = 'Canvelis theme.json';
    final bytes = utf8.encode(jsonEncode(library.current));
    if (Platform.isIOS) {
      await const MethodChannel('canvelis/export').invokeMethod<void>('exportTheme', bytes);
      return;
    }
    final path = Platform.isAndroid
        ? await androidExportChannel.invokeMethod<String>('createDocument', {'suggestedName': name, 'mimeType': 'application/json'})
        : (await getSaveLocation(suggestedName: name, acceptedTypeGroups: [_json]))?.path;
    if (path != null && (await saveExportCancellable(path, bytes)).fail != null) throw const FileSystemException();
  }

  Future<void> _act(BuildContext context, _Action action) async {
    switch (action) {
      case _Action.restore:
        save(settings.restoreTheme());
      case _Action.remove:
        save(settings.copyWith(themes: library.remove()));
      case _Action.export:
      case _Action.import:
        try {
          if (action == _Action.export) return await _export();
          final file = await openFile(acceptedTypeGroups: [_json]);
          if (file == null) return;
          if (await file.length() > 16384) throw const FormatException();
          final palette = AppPalette.decode(await file.readAsString());
          if (palette == null) throw const FormatException();
          if (context.mounted) save(settings.copyWith(themes: library.add(palette)));
        } catch (_) {
          if (!context.mounted) return;
          onError(action == _Action.import
              ? "Couldn't open this theme. Choose a Canvelis theme file."
              : "Couldn't save this theme.");
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final brightness = Theme.of(context).brightness;
    return LayoutBuilder(builder: (context, constraints) {
      final narrow = constraints.maxWidth < 420;
      final width = (constraints.maxWidth - 12) / 2;
      return Column(children: [
        Row(children: [
          for (final (mode, name, icon) in [
            (ThemeChoice.system, 'System', Icons.desktop_windows_outlined),
            (ThemeChoice.light, 'Light', Icons.light_mode_outlined),
            (ThemeChoice.dark, 'Dark', Icons.dark_mode_outlined),
          ]) ...[
            Expanded(child: Semantics(selected: mode == settings.themeChoice, child: OutlinedButton(
              onPressed: () => save(settings.copyWith(themeChoice: mode)),
              style: OutlinedButton.styleFrom(
                backgroundColor: mode == settings.themeChoice ? t.selected : t.surface,
                side: mode == settings.themeChoice ? BorderSide(color: t.accent, width: 2) : null,
                foregroundColor: t.ink,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: FittedBox(child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, size: narrow ? 16 : 20),
                const SizedBox(width: 4),
                Text(name),
              ])),
            ))),
            const SizedBox(width: 4),
          ],
          PopupMenuButton<_Action>(
            popUpAnimationStyle: AnimationStyle.noAnimation,
            tooltip: 'Theme options',
            icon: const Icon(Icons.more_horiz),
            onSelected: (action) => _act(context, action),
            itemBuilder: (context) => [
              for (final (action, text) in [
                (_Action.import, 'Import…'),
                (_Action.export, 'Export…'),
                if (library.custom) (_Action.remove, 'Remove theme'),
                (_Action.restore, 'Restore Canvelis'),
              ]) PopupMenuItem(height: 32, value: action, child: Text(text)),
            ],
          ),
        ]),
        const SizedBox(height: 16),
        Wrap(spacing: 12, runSpacing: 12, children: [
          for (final palette in [...library.all, null])
            SizedBox(width: width, child: _tile(context, t, palette, brightness, narrow)),
        ]),
      ]);
    });
  }

  Widget _tile(BuildContext context, BrandTokens t, AppPalette? palette, Brightness brightness, bool narrow) {
    final selected = palette?.name == library.selected;
    final preview = BrandTokens.resolve(palette ?? library.current, brightness);
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: palette == null ? () => _customize(context) : () => save(settings.copyWith(themes: library.select(palette.name))),
        child: FocusRing(child: Padding(
          padding: const EdgeInsets.all(4),
          child: Column(children: [
            AspectRatio(
              aspectRatio: narrow ? 1.55 : 2.08,
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  border: Border.all(color: selected ? t.accent : t.edge, width: selected ? 3 : 1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: ClipRRect(borderRadius: BorderRadius.circular(10),
                  child: CustomPaint(painter: _Preview(preview))),
              ),
            ),
            const SizedBox(height: 6),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              if (palette == null) ...[
                Icon(Icons.add, size: 18, color: t.accent),
                const SizedBox(width: 4),
              ],
              Flexible(child: Text(palette?.name ?? 'Customize', maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: selected ? t.markerText : t.ink, fontWeight: selected ? FontWeight.w700 : FontWeight.w600))),
            ]),
          ]),
        )),
      ),
    );
  }
}

class _Preview extends CustomPainter {
  const _Preview(this.t);

  final BrandTokens t;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = t.desk);
    final scale = math.min(size.width / 150, size.height / 106);
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(scale);
    canvas.translate(-110, -53);
    final dots = Paint()..color = t.ink.withValues(alpha: .23);
    for (var x = 5.0; x < 220; x += 10) {
      for (var y = 5.0; y < 106; y += 10) {
        canvas.drawCircle(Offset(x, y), .85, dots);
      }
    }
    final accent = t.markerText;
    canvas.drawCircle(const Offset(137, 51), 12, Paint()..color = accent);
    final stroke = Paint()
      ..color = t.ink
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.7;
    canvas.drawPath(Path()
      ..moveTo(46, 86)..lineTo(73, 60)..lineTo(80, 65)..lineTo(103, 39)..lineTo(142, 82)
      ..moveTo(128, 66)..lineTo(149, 53)..lineTo(178, 85)
      ..moveTo(90, 54)..lineTo(99, 55)..lineTo(105, 49)..lineTo(110, 55)..lineTo(117, 54)
      ..moveTo(60, 87)..quadraticBezierTo(96, 82, 159, 87)..moveTo(82, 93)..lineTo(127, 92), stroke);
    canvas.drawPath(Path()
      ..moveTo(61, 46)..quadraticBezierTo(67, 44, 71, 49)..quadraticBezierTo(74, 42, 82, 42)
      ..moveTo(54, 38)..lineTo(59, 39)..lineTo(63, 35), stroke..color = accent);
    canvas.drawRRect(RRect.fromLTRBR(56, 6, 164, 30, const Radius.circular(10)), Paint()..color = t.surface);
    canvas.drawRRect(RRect.fromLTRBR(59, 8, 80, 28, const Radius.circular(7)), Paint()..color = accent);
    stroke.strokeWidth = 1.8;
    canvas.drawPath(Path()..moveTo(65, 20)..lineTo(72, 13)..lineTo(75, 16)..lineTo(68, 23)..lineTo(65, 23)..close(),
      stroke..color = swatchInk(accent));
    canvas.drawPath(Path()..moveTo(87, 19)..lineTo(93, 13)..lineTo(98, 18)..lineTo(93, 23)..lineTo(90, 23)..close()
      ..moveTo(106, 14)..lineTo(116, 14)..moveTo(111, 14)..lineTo(111, 23)
      ..addRect(const Rect.fromLTWH(124, 14, 10, 9))..moveTo(143, 18)..lineTo(155, 18)..moveTo(149, 12)..lineTo(149, 24),
      stroke..color = t.ink);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Preview oldDelegate) => oldDelegate.t != t;
}

enum _Part {
  bars('Bars and menus', 'Toolbar, dialogs and settings'),
  desk('Background', 'Behind the paper and selected items'),
  text('Text and icons', 'Also used for main buttons'),
  accent('Accent', 'Selected themes and page numbers');

  const _Part(this.label, this.hint);
  final String label;
  final String hint;

  Color chosen(ThemeColors colors) => Color(switch (this) {
    bars => colors.bars, desk => colors.desk, text => colors.text, accent => colors.accent,
  } | 0xff000000);

  Color used(BrandTokens t) => switch (this) {
    bars => t.surface, desk => t.desk, text => t.ink, accent => t.penTip,
  };

  ThemeColors change(ThemeColors colors, int rgb) => switch (this) {
    bars => colors.copyWith(bars: rgb), desk => colors.copyWith(desk: rgb),
    text => colors.copyWith(text: rgb), accent => colors.copyWith(accent: rgb),
  };
}

class _ThemeEditor extends StatefulWidget {
  const _ThemeEditor(this.palette, this.mode);
  final AppPalette palette;
  final Brightness mode;

  @override
  State<_ThemeEditor> createState() => _ThemeEditorState();
}

class _ThemeEditorState extends State<_ThemeEditor> {
  late var draft = widget.palette;
  late var mode = widget.mode;
  _Part? editing;

  ThemeColors get colors => mode == Brightness.light ? draft.light : draft.dark;

  void change(_Part part, Color color) {
    final next = part.change(colors, color.toARGB32() & 0xffffff);
    setState(() => draft = mode == Brightness.light
        ? AppPalette(draft.name, next, draft.dark)
        : AppPalette(draft.name, draft.light, next));
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final preview = BrandTokens.resolve(draft, mode);
    final part = editing;
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: BorderSide(color: t.edge)),
      child: SizedBox(width: 380, child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (part != null) Row(children: [
            IconButton(tooltip: 'Back', onPressed: () => setState(() => editing = null), icon: const BackButtonIcon()),
            Expanded(child: Text(mode == Brightness.light ? 'Light' : 'Dark', style: Theme.of(context).textTheme.titleLarge)),
          ]),
          Flexible(child: SingleChildScrollView(
            key: ValueKey(part),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (part == null) ...[
                Text('Customize theme', style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 12),
                SegmentedButton<Brightness>(
                  segments: const [
                    ButtonSegment(value: Brightness.light, label: Text('Light')),
                    ButtonSegment(value: Brightness.dark, label: Text('Dark')),
                  ],
                  selected: {mode},
                  onSelectionChanged: (value) => setState(() => mode = value.single),
                  showSelectedIcon: false,
                  style: SegmentedButton.styleFrom(
                    minimumSize: const Size(48, 48), backgroundColor: t.surface, foregroundColor: t.ink,
                    selectedBackgroundColor: t.selected, selectedForegroundColor: t.ink,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              ClipRRect(borderRadius: BorderRadius.circular(10),
                child: CustomPaint(size: const Size.fromHeight(106), painter: _Preview(preview))),
              const SizedBox(height: 8),
              if (part == null)
                for (final item in _Part.values) row(item, preview, t)
              else ...[
                row(part, preview, t),
                const SizedBox(height: 12),
                ColorPickerPanel.live(initial: part.chosen(colors), onChanged: (color) => change(part, color)),
                for (final item in _Part.values)
                  if (item != part && item.used(preview) != item.chosen(colors)) row(item, preview, t),
              ],
            ]),
          )),
          const SizedBox(height: 12),
          Wrap(alignment: WrapAlignment.end, spacing: 8, children: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, draft), child: const Text('Save')),
          ]),
        ]),
      )),
    );
  }

  Widget row(_Part part, BrandTokens preview, BrandTokens t) {
    final chosen = part.chosen(colors);
    final used = part.used(preview);
    final direction = used.computeLuminance() > chosen.computeLuminance() ? 'lighter' : 'darker';
    final hint = used == chosen ? part.hint : 'Made $direction to keep text readable';
    final hex = '#${used.toARGB32().toRadixString(16).substring(2).toUpperCase()}';
    final content = Container(
      constraints: const BoxConstraints(minHeight: 64),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: t.line))),
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(children: [
        Container(width: 32, height: 32, decoration: BoxDecoration(
          shape: BoxShape.circle, color: used, border: Border.all(color: t.edge))),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(part.label, style: TextStyle(color: t.ink, fontWeight: FontWeight.w600)),
          Text(hint, style: TextStyle(color: t.graphite, fontSize: 12)),
        ])),
        const SizedBox(width: 6),
        Text(hex, style: TextStyle(fontFamily: 'IBMPlexMono', fontSize: 12, color: t.ink)),
      ]),
    );
    if (editing != null) return Semantics(liveRegion: true, child: content);
    return Semantics(button: true, child: InkWell(
      onTap: () => setState(() => editing = part),
      child: FocusRing(child: content),
    ));
  }
}
