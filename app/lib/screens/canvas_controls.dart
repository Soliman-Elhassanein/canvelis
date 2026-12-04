import 'package:flutter/material.dart';

import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'settings_sheet.dart';

/// Compact canvas top card showing navigation, title, Home, and More actions.
class CanvasTopBar extends StatelessWidget {
  const CanvasTopBar({
    super.key,
    required this.title,
    required this.onHome,
    required this.onMore,
    this.onBack,
    this.cardKey,
  });

  final String title;
  final VoidCallback? onBack;
  final VoidCallback onHome;
  final VoidCallback onMore;
  final Key? cardKey;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Material(
          key: cardKey,
          color: Colors.white,
          surfaceTintColor: Colors.white,
          elevation: 2,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: const BorderSide(color: Color(0xFFE3E3E6)),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (onBack != null)
                  IconButton(
                    tooltip: 'Back',
                    style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
                    icon: const Icon(
                      Icons.arrow_back,
                      color: Color(0xFF1D1D1F),
                      semanticLabel: 'Back to canvases',
                    ),
                    onPressed: onBack,
                  ),
                Flexible(
                  child: Padding(
                    padding: EdgeInsets.only(left: onBack == null ? 12 : 4, right: 4),
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF1D1D1F),
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Home',
                  style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
                  icon: const Icon(
                    Icons.center_focus_strong,
                    color: Color(0xFF1D1D1F),
                    semanticLabel: 'Home, reset view to 1x',
                  ),
                  onPressed: onHome,
                ),
                IconButton(
                  tooltip: 'More',
                  style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
                  icon: const Icon(
                    Icons.more_horiz,
                    color: Color(0xFF1D1D1F),
                    semanticLabel: 'More canvas options',
                  ),
                  onPressed: onMore,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Floating drawing tool dock supporting left, right, top, and bottom placement.
class CanvasToolDock extends StatelessWidget {
  const CanvasToolDock({
    super.key,
    required this.position,
    required this.selectedTool,
    required this.canUndo,
    required this.canRedo,
    required this.onSelectTool,
    required this.onUndo,
    required this.onRedo,
    this.dockKey,
  });

  final ToolPosition position;
  final core.Tool selectedTool;
  final bool canUndo;
  final bool canRedo;
  final ValueChanged<core.Tool> onSelectTool;
  final VoidCallback? onUndo;
  final VoidCallback? onRedo;
  final Key? dockKey;

  bool get _isVertical =>
      position == ToolPosition.left || position == ToolPosition.right;

  @override
  Widget build(BuildContext context) {
    final items = <Widget>[
      for (final (tool, icon, label) in const [
        (core.Tool.draw, Icons.edit, 'Pen'),
        (core.Tool.erasePart, Icons.auto_fix_normal, 'Erase part'),
        (core.Tool.eraseStroke, Icons.delete_sweep, 'Erase stroke'),
      ])
        IconButton(
          isSelected: selectedTool == tool,
          selectedIcon: Icon(
            icon,
            color: const Color(0xFF283593),
            semanticLabel: label,
          ),
          style: IconButton.styleFrom(
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(48, 48),
            backgroundColor: selectedTool == tool ? const Color(0xFFE8EAF6) : null,
          ),
          icon: Icon(
            icon,
            color: selectedTool == tool ? const Color(0xFF283593) : const Color(0xFF1D1D1F),
            semanticLabel: label,
          ),
          tooltip: label,
          onPressed: () => onSelectTool(tool),
        ),
      _isVertical
          ? const SizedBox(width: 28, child: Divider(height: 8, color: Color(0xFFE3E3E6)))
          : const SizedBox(height: 28, child: VerticalDivider(width: 8, color: Color(0xFFE3E3E6))),
      IconButton(
        style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
        icon: Icon(
          Icons.undo,
          color: canUndo ? const Color(0xFF1D1D1F) : const Color(0xFFB0B0B6),
          semanticLabel: 'Undo',
        ),
        tooltip: 'Undo',
        onPressed: canUndo ? onUndo : null,
      ),
      IconButton(
        style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
        icon: Icon(
          Icons.redo,
          color: canRedo ? const Color(0xFF1D1D1F) : const Color(0xFFB0B0B6),
          semanticLabel: 'Redo',
        ),
        tooltip: 'Redo',
        onPressed: canRedo ? onRedo : null,
      ),
    ];

    return Material(
      key: dockKey,
      color: Colors.white,
      surfaceTintColor: Colors.white,
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: Color(0xFFE3E3E6)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: _isVertical
            ? SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: items),
              )
            : SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(mainAxisSize: MainAxisSize.min, children: items),
              ),
      ),
    );
  }
}

/// Fading pill showing the current formatted zoom readout while zooming.
class ZoomReadoutOverlay extends StatelessWidget {
  const ZoomReadoutOverlay({
    super.key,
    required this.text,
    required this.visible,
  });

  static const _superscriptMap = {
    '⁰': '0',
    '¹': '1',
    '²': '2',
    '³': '3',
    '⁴': '4',
    '⁵': '5',
    '⁶': '6',
    '⁷': '7',
    '⁸': '8',
    '⁹': '9',
  };

  /// Splits trailing Unicode superscripts into ASCII exponent digits for uniform UI font rendering.
  static (String base, String? exponent) splitSuperscript(String text) {
    final chars = text.runes.map(String.fromCharCode).toList();
    var split = chars.length;
    while (split > 0 && _superscriptMap.containsKey(chars[split - 1])) {
      split--;
    }
    if (split == chars.length) return (text, null);
    final base = chars.take(split).join();
    final exponent = chars.skip(split).map((c) => _superscriptMap[c]!).join();
    return (base, exponent);
  }

  final String text;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    final (base, exponent) = splitSuperscript(text);
    const baseStyle = TextStyle(
      color: Colors.white,
      fontSize: 13,
      fontWeight: FontWeight.w600,
      height: 1.2,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    const expStyle = TextStyle(
      color: Colors.white,
      fontSize: 9.5,
      fontWeight: FontWeight.w600,
      height: 1.0,
      fontFeatures: [FontFeature.tabularFigures()],
    );

    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: visible ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 150),
        child: Semantics(
          liveRegion: true,
          label: 'Zoom $text',
          excludeSemantics: true,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFF1D1D1F),
              borderRadius: BorderRadius.circular(999),
            ),
            child: exponent == null
                ? Text(base, style: baseStyle)
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(base, style: baseStyle),
                      Padding(
                        padding: const EdgeInsets.only(left: 1),
                        child: Transform.translate(
                          offset: const Offset(0, -1.5),
                          child: Text(exponent, style: expStyle),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

/// Opens the More menu containing per-canvas toolbar placement and canvas controls.
Future<void> showCanvasMoreSheet({
  required BuildContext context,
  required double viewportWidth,
  required ToolPosition effectivePosition,
  required bool hasPositionOverride,
  required double smoothing,
  required bool prediction,
  required bool showInkToggle,
  required bool inkWanted,
  required ValueChanged<double> onSmoothingChanged,
  required ValueChanged<bool> onPredictionChanged,
  required ValueChanged<bool> onInkChanged,
  required Future<void> Function() onExport,
  Future<void> Function(ToolPosition)? onSelectToolPosition,
  Future<void> Function()? onResetToolPosition,
}) {
  Widget body(BuildContext sheetContext) => _CanvasMoreBody(
    effectivePosition: effectivePosition,
    hasPositionOverride: hasPositionOverride,
    smoothing: smoothing,
    prediction: prediction,
    showInkToggle: showInkToggle,
    inkWanted: inkWanted,
    onSelectToolPosition: onSelectToolPosition,
    onResetToolPosition: onResetToolPosition,
    onSmoothingChanged: onSmoothingChanged,
    onPredictionChanged: onPredictionChanged,
    onInkChanged: onInkChanged,
    onExport: onExport,
    onClose: () => Navigator.of(sheetContext).pop(),
  );

  if (viewportWidth < 600) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: body,
    );
  }

  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400, maxHeight: 620),
        child: body(dialogContext),
      ),
    ),
  );
}

class _CanvasMoreBody extends StatefulWidget {
  const _CanvasMoreBody({
    required this.effectivePosition,
    required this.hasPositionOverride,
    required this.smoothing,
    required this.prediction,
    required this.showInkToggle,
    required this.inkWanted,
    required this.onSelectToolPosition,
    required this.onResetToolPosition,
    required this.onSmoothingChanged,
    required this.onPredictionChanged,
    required this.onInkChanged,
    required this.onExport,
    required this.onClose,
  });

  final ToolPosition effectivePosition;
  final bool hasPositionOverride;
  final double smoothing;
  final bool prediction;
  final bool showInkToggle;
  final bool inkWanted;
  final Future<void> Function(ToolPosition)? onSelectToolPosition;
  final Future<void> Function()? onResetToolPosition;
  final ValueChanged<double> onSmoothingChanged;
  final ValueChanged<bool> onPredictionChanged;
  final ValueChanged<bool> onInkChanged;
  final Future<void> Function() onExport;
  final VoidCallback onClose;

  @override
  State<_CanvasMoreBody> createState() => _CanvasMoreBodyState();
}

class _CanvasMoreBodyState extends State<_CanvasMoreBody> {
  late ToolPosition _position = widget.effectivePosition;
  late bool _hasOverride = widget.hasPositionOverride;
  late double _smoothing = widget.smoothing;
  late bool _prediction = widget.prediction;
  late bool _inkWanted = widget.inkWanted;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Canvas options',
                  style: TextStyle(
                    fontSize: 18,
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
                icon: const Icon(
                  Icons.close,
                  color: Color(0xFF1D1D1F),
                  semanticLabel: 'Close options',
                ),
                onPressed: widget.onClose,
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
                if (widget.onSelectToolPosition != null) ...[
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Tools for this canvas',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF1D1D1F),
                          ),
                        ),
                      ),
                      if (_hasOverride && widget.onResetToolPosition != null)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.standard,
                            minimumSize: const Size(64, 48),
                          ),
                          onPressed: () async {
                            await widget.onResetToolPosition!();
                            if (mounted) setState(() => _hasOverride = false);
                          },
                          child: const Text('Use default'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ToolPositionSelector(
                    selected: _position,
                    onSelected: (pos) async {
                      setState(() {
                        _position = pos;
                        _hasOverride = true;
                      });
                      await widget.onSelectToolPosition!(pos);
                    },
                  ),
                  const SizedBox(height: 16),
                  const Divider(height: 1, color: Color(0xFFE3E3E6)),
                  const SizedBox(height: 12),
                ],
                const Text(
                  'Smoothing',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF1D1D1F),
                  ),
                ),
                Slider(
                  value: _smoothing,
                  activeColor: const Color(0xFF3F51B5),
                  onChanged: (value) {
                    setState(() => _smoothing = value);
                    widget.onSmoothingChanged(value);
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Prediction'),
                  activeThumbColor: const Color(0xFF3F51B5),
                  value: _prediction,
                  onChanged: (value) {
                    setState(() => _prediction = value);
                    widget.onPredictionChanged(value);
                  },
                ),
                if (widget.showInkToggle)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Ink layer'),
                    activeThumbColor: const Color(0xFF3F51B5),
                    value: _inkWanted,
                    onChanged: (value) {
                      setState(() => _inkWanted = value);
                      widget.onInkChanged(value);
                    },
                  ),
                const SizedBox(height: 8),
                Semantics(
                  button: true,
                  label: 'Export run records',
                  child: Tooltip(
                    message: 'Export run records',
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: widget.onExport,
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.standard,
                          foregroundColor: const Color(0xFF1D1D1F),
                          side: const BorderSide(color: Color(0xFFE3E3E6)),
                          minimumSize: const Size(120, 48),
                        ),
                        icon: const Icon(Icons.upload_file_outlined),
                        label: const Text('Export'),
                      ),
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

/// One-time device popup shown after the first pen stroke lifts.
Future<void> showPenDetectedDialog({
  required BuildContext context,
  required bool initialPalmRejection,
  required bool initialFingerToPan,
  required Future<void> Function({required bool palmRejection, required bool fingerToPan})
  onChanged,
}) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => _PenDetectedDialog(
      initialPalmRejection: initialPalmRejection,
      initialFingerToPan: initialFingerToPan,
      onChanged: onChanged,
    ),
  );
}

class _PenDetectedDialog extends StatefulWidget {
  const _PenDetectedDialog({
    required this.initialPalmRejection,
    required this.initialFingerToPan,
    required this.onChanged,
  });

  final bool initialPalmRejection;
  final bool initialFingerToPan;
  final Future<void> Function({required bool palmRejection, required bool fingerToPan})
  onChanged;

  @override
  State<_PenDetectedDialog> createState() => _PenDetectedDialogState();
}

class _PenDetectedDialogState extends State<_PenDetectedDialog> {
  late bool _palmRejection = widget.initialPalmRejection;
  late bool _fingerToPan = widget.initialFingerToPan;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: const Color(0xFFE8EAF6),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.edit, color: Color(0xFF3F51B5), size: 20),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      'Pen detected',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF1D1D1F),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Text(
                'Tune how touch behaves while you draw. You can change these anytime in Settings.',
                style: TextStyle(fontSize: 13, height: 1.4, color: Color(0xFF5F6368)),
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Palm rejection'),
                subtitle: const Text('Ignore touch while your pen is active'),
                activeThumbColor: const Color(0xFF3F51B5),
                value: _palmRejection,
                onChanged: (value) async {
                  setState(() => _palmRejection = value);
                  await widget.onChanged(
                    palmRejection: value,
                    fingerToPan: _fingerToPan,
                  );
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Finger to pan'),
                subtitle: const Text('Drag with one finger to pan the canvas'),
                activeThumbColor: const Color(0xFF3F51B5),
                value: _fingerToPan,
                onChanged: (value) async {
                  setState(() => _fingerToPan = value);
                  await widget.onChanged(
                    palmRejection: _palmRejection,
                    fingerToPan: value,
                  );
                },
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: Semantics(
                  button: true,
                  label: 'Done',
                  child: Tooltip(
                    message: 'Done',
                    child: FilledButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.standard,
                        backgroundColor: const Color(0xFF3F51B5),
                        minimumSize: const Size(88, 48),
                      ),
                      child: const Text('Done'),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
