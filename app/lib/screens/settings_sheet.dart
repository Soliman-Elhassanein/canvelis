import 'package:flutter/material.dart';

import '../settings.dart';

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
          backgroundColor: Colors.white,
          body: SafeArea(child: buildBody(sheetContext)),
        ),
      ),
    );
  }

  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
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
    final activePosition = _settings.effectiveDefaultPosition(widget.viewportWidth);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Settings',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF1D1D1F),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                style: IconButton.styleFrom(
                  visualDensity: VisualDensity.standard,
                  minimumSize: const Size(48, 48),
                ),
                onPressed: widget.onClose,
                icon: const Icon(
                  Icons.close,
                  color: Color(0xFF1D1D1F),
                  semanticLabel: 'Close settings',
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1, color: Color(0xFFE3E3E6)),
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
                      color: const Color(0xFFFCEEEE),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _error!,
                      style: const TextStyle(fontSize: 13, color: Color(0xFF8C1D18)),
                    ),
                  ),
                ],
                const Text(
                  'Canvas folder',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF1D1D1F),
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF4F4F6),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFFE3E3E6)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _settings.canvasFolder ?? 'Not set',
                          style: const TextStyle(fontSize: 13, color: Color(0xFF1D1D1F)),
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
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.standard,
                              foregroundColor: const Color(0xFF1D1D1F),
                              side: const BorderSide(color: Color(0xFFE3E3E6)),
                              minimumSize: const Size(76, 48),
                            ),
                            child: const Text('Change'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                const Text(
                  'Default tool position',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF1D1D1F),
                  ),
                ),
                const SizedBox(height: 8),
                ToolPositionSelector(
                  selected: activePosition,
                  onSelected: (pos) => _save(_settings.copyWith(defaultToolPosition: pos)),
                ),
                const SizedBox(height: 20),
                const Divider(height: 1, color: Color(0xFFE3E3E6)),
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
                      subtitle: const Text(
                        'Ignore touch while your pen is near or drawing',
                        style: TextStyle(fontSize: 13, color: Color(0xFF5F6368)),
                      ),
                      activeThumbColor: const Color(0xFF3F51B5),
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
                      subtitle: const Text(
                        'Drag with one finger to move around the canvas',
                        style: TextStyle(fontSize: 13, color: Color(0xFF5F6368)),
                      ),
                      activeThumbColor: const Color(0xFF3F51B5),
                      value: _settings.fingerToPan,
                      onChanged: (value) => _save(_settings.copyWith(fingerToPan: value)),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Four-way toolbar placement picker shared by Settings and per-canvas More options.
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
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final pos in ToolPosition.values)
          _PositionOptionButton(
            label: labelFor(pos),
            selected: selected == pos,
            onPressed: () => onSelected(pos),
          ),
      ],
    );
  }
}

class _PositionOptionButton extends StatelessWidget {
  const _PositionOptionButton({
    required this.label,
    required this.selected,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: 'Tool position $label',
      child: Tooltip(
        message: 'Place tools on $label',
        child: InkWell(
          onTap: onPressed,
          borderRadius: BorderRadius.circular(8),
          child: Container(
            constraints: const BoxConstraints(minWidth: 72, minHeight: 48),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: selected ? const Color(0xFFE8EAF6) : Colors.white,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: selected ? const Color(0xFF3F51B5) : const Color(0xFFE3E3E6),
              ),
            ),
            alignment: Alignment.center,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? const Color(0xFF283593) : const Color(0xFF1D1D1F),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
