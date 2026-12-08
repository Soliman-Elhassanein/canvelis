import 'package:flutter/material.dart';

import '../settings.dart';
import '../theme/brand.dart';
import '../theme/wordmark.dart';
import 'first_run.dart';

/// Opens Settings as a full-screen dialog on phones (< 600 px) and a centered dialog on wider screens.
Future<void> showSettingsSheet({
  required BuildContext context,
  required DeviceSettings initialSettings,
  required double viewportWidth,
  required Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged,
  required Future<String?> Function() onPickFolder,
}) {
  Widget buildBody(BuildContext sheetContext) => SettingsSheetContent(
    initialSettings: initialSettings,
    viewportWidth: viewportWidth,
    onSettingsChanged: onSettingsChanged,
    onPickFolder: onPickFolder,
    onClose: () => Navigator.of(sheetContext).pop(),
  );

  if (viewportWidth < 600) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (sheetContext) => Scaffold(
          backgroundColor: BrandTokens.of(sheetContext).surface,
          body: SafeArea(child: buildBody(sheetContext)),
        ),
      ),
    );
  }

  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 680),
        child: buildBody(dialogContext),
      ),
    ),
  );
}

/// Interactive body of the Settings dialog/sheet.
class SettingsSheetContent extends StatefulWidget {
  const SettingsSheetContent({
    super.key,
    required this.initialSettings,
    required this.viewportWidth,
    required this.onSettingsChanged,
    required this.onPickFolder,
    required this.onClose,
  });

  final DeviceSettings initialSettings;
  final double viewportWidth;
  final Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged;
  final Future<String?> Function() onPickFolder;
  final VoidCallback onClose;

  @override
  State<SettingsSheetContent> createState() => _SettingsSheetContentState();
}

class _SettingsSheetContentState extends State<SettingsSheetContent> {
  late DeviceSettings _settings = widget.initialSettings;
  late DeviceSettings _lastCommitted = widget.initialSettings;
  int _saveSeq = 0;
  bool _busy = false;
  String? _error;

  Future<void> _save(DeviceSettings next) async {
    final seq = ++_saveSeq;
    setState(() {
      _settings = next;
      _error = null;
    });
    try {
      final committed = await widget.onSettingsChanged(next);
      _lastCommitted = committed;
      if (mounted && seq == _saveSeq) {
        setState(() => _settings = committed);
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        if (seq == _saveSeq) _settings = _lastCommitted;
        _error = '$error';
      });
    }
  }

  Future<void> _changeFolder() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final picked = await widget.onPickFolder();
      if (picked != null && picked.isNotEmpty) {
        await _save(_settings.copyWith(canvasFolder: picked));
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final heading = TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink);
    final activePosition = _settings.effectiveDefaultPosition(widget.viewportWidth);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: Text('Settings', style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: t.ink)),
              ),
              IconButton(
                tooltip: 'Close',
                style: IconButton.styleFrom(
                  visualDensity: VisualDensity.standard,
                  minimumSize: const Size(48, 48),
                ),
                onPressed: widget.onClose,
                icon: Icon(Icons.close, color: t.ink, semanticLabel: 'Close settings'),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_error != null) ...[
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 16),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: t.desk,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: t.danger),
                    ),
                    child: Row(children: [
                      Icon(Icons.error_outline, size: 18, color: t.danger),
                      const SizedBox(width: 8),
                      Expanded(child: Text(_error!, style: TextStyle(fontSize: 13, color: t.ink))),
                    ]),
                  ),
                ],
                Text('Canvas folder', style: heading),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: t.desk,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: t.line),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _settings.canvasFolder ?? 'Not set',
                          style: TextStyle(fontSize: 13, color: t.ink),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Semantics(
                        button: true,
                        label: 'Change canvas folder',
                        child: Tooltip(
                          message: 'Change canvas folder',
                          child: OutlinedButton(
                            onPressed: _busy ? null : _changeFolder,
                            style: OutlinedButton.styleFrom(minimumSize: const Size(76, 48)),
                            child: const Text('Change'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                Text('Default tool position', style: heading),
                const SizedBox(height: 8),
                ToolPositionSelector(
                  selected: activePosition,
                  onSelected: (pos) => _save(_settings.copyWith(defaultToolPosition: pos)),
                ),
                const SizedBox(height: 20),
                const Divider(height: 1),
                const SizedBox(height: 8),
                Semantics(
                  toggled: _settings.palmRejection,
                  label: 'Palm rejection',
                  child: Tooltip(
                    message: 'Ignore touch while your pen is active',
                    child: SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        'Palm rejection',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
                      ),
                      subtitle: Text(
                        'Ignore touch while your pen is near or drawing',
                        style: TextStyle(fontSize: 13, color: t.graphite),
                      ),
                      value: _settings.palmRejection,
                      onChanged: (value) => _save(_settings.copyWith(palmRejection: value)),
                    ),
                  ),
                ),
                Semantics(
                  toggled: _settings.fingerToPan,
                  label: 'Finger to pan',
                  child: Tooltip(
                    message: 'Pan with one finger instead of drawing',
                    child: SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        'Finger to pan',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
                      ),
                      subtitle: Text(
                        'Drag with one finger to move around the canvas',
                        style: TextStyle(fontSize: 13, color: t.graphite),
                      ),
                      value: _settings.fingerToPan,
                      onChanged: (value) => _save(_settings.copyWith(fingerToPan: value)),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                const Divider(height: 1),
                const SizedBox(height: 20),
                Text('Theme', style: heading),
                const SizedBox(height: 8),
                OptionRow<ThemeChoice>(
                  values: ThemeChoice.values,
                  selected: _settings.themeChoice,
                  label: (choice) => switch (choice) {
                    ThemeChoice.system => 'System',
                    ThemeChoice.light => 'Light',
                    ThemeChoice.dark => 'Dark',
                  },
                  semanticsPrefix: 'Theme',
                  tooltipPrefix: 'Use theme',
                  onSelected: (choice) => _save(_settings.copyWith(themeChoice: choice)),
                ),
                const SizedBox(height: 24),
                const Divider(height: 1),
                const SizedBox(height: 20),
                Text('About', style: heading),
                const SizedBox(height: 12),
                const Wordmark(size: 32),
                const SizedBox(height: 6),
                Text(
                  FirstRunScreen.slogan,
                  style: TextStyle(fontFamily: 'InstrumentSerif', fontStyle: FontStyle.italic, fontSize: 20, color: t.ink),
                ),
                const SizedBox(height: 4),
                Text(
                  'Every page has room around it, and every canvas goes deeper.',
                  style: TextStyle(fontSize: 13, height: 1.45, color: t.graphite),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Four-way toolbar placement picker shared by Settings and per-canvas options.
class ToolPositionSelector extends StatelessWidget {
  const ToolPositionSelector({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final ToolPosition selected;
  final ValueChanged<ToolPosition> onSelected;

  static String labelFor(ToolPosition position) => switch (position) {
    ToolPosition.left => 'Left',
    ToolPosition.right => 'Right',
    ToolPosition.top => 'Top',
    ToolPosition.bottom => 'Bottom',
  };

  @override
  Widget build(BuildContext context) => OptionRow<ToolPosition>(
    values: ToolPosition.values,
    selected: selected,
    label: labelFor,
    semanticsPrefix: 'Tool position',
    tooltipPrefix: 'Place tools on',
    onSelected: onSelected,
  );
}

/// A row of mutually exclusive choices, each at least 48 px tall.
class OptionRow<T> extends StatelessWidget {
  const OptionRow({
    super.key,
    required this.values,
    required this.selected,
    required this.label,
    required this.semanticsPrefix,
    required this.tooltipPrefix,
    required this.onSelected,
  });

  final List<T> values;
  final T selected;
  final String Function(T) label;
  final String semanticsPrefix;
  final String tooltipPrefix;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final value in values)
          Semantics(
            button: true,
            selected: value == selected,
            label: '$semanticsPrefix ${label(value)}',
            child: Tooltip(
              message: '$tooltipPrefix ${label(value)}',
              child: InkWell(
                onTap: () => onSelected(value),
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  constraints: const BoxConstraints(minWidth: 72, minHeight: 48),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: value == selected ? t.ink : t.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: value == selected ? t.ink : t.line),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    label(value),
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: value == selected ? FontWeight.w600 : FontWeight.w500,
                      color: value == selected ? t.onInk : t.ink,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
