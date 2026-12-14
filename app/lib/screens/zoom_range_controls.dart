import 'package:flutter/material.dart';

import '../theme/brand.dart';

/// Absolute zoom bounds for any limited-zoom canvas.
const double kMinLimitedZoom = 0.1;
const double kMaxLimitedZoom = 16.0;

/// Parses a positive zoom factor or ratio such as `1/10`, `0.5`, `4`, or `16×`.
double? parseZoomInput(String raw) {
  var clean = raw.trim().replaceAll('×', '').replaceAll('x', '').replaceAll('X', '').trim();
  if (clean.isEmpty) return null;
  if (clean.contains('/')) {
    final parts = clean.split('/');
    if (parts.length != 2) return null;
    final num = double.tryParse(parts[0].trim());
    final den = double.tryParse(parts[1].trim());
    if (num == null || den == null || !num.isFinite || !den.isFinite || num <= 0 || den <= 0) {
      return null;
    }
    final ratio = num / den;
    return ratio.isFinite && ratio > 0 ? ratio : null;
  }
  final value = double.tryParse(clean);
  if (value == null || !value.isFinite || value <= 0) return null;
  return value;
}

/// Formats a magnification as editable text such as `1/10`, `1/2`, `1`, `4`, or `16`.
String formatZoomInput(double mag) {
  if (!mag.isFinite || mag <= 0) return '1';
  if ((mag - kMinLimitedZoom).abs() < 1e-6) return '1/10';
  if (mag >= 1.0 - 1e-6) {
    final rounded = mag.round();
    if ((mag - rounded).abs() < 1e-4) return '$rounded';
    return _trimDecimal(mag);
  }
  final reciprocal = 1.0 / mag;
  final roundedReciprocal = reciprocal.round();
  if (roundedReciprocal >= 2 && roundedReciprocal <= 10 && (reciprocal - roundedReciprocal).abs() < 1e-3) {
    return '1/$roundedReciprocal';
  }
  return _trimDecimal(mag);
}

String _trimDecimal(double value) {
  final fixed = value.toStringAsFixed(2);
  if (!fixed.contains('.')) return fixed;
  return fixed.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
}

/// Formats a configured zoom range for read-only summaries, e.g. `1/10× to 16×`.
String formatZoomRangeSummary(double minMag, double maxMag) =>
    '${formatZoomInput(minMag)}× to ${formatZoomInput(maxMag)}×';

/// Validates `[minRaw]` and `[maxRaw]` against `1/10 <= min < max <= 16`.
({double? min, double? max, String? error}) validateZoomRange(String minRaw, String maxRaw) {
  final min = parseZoomInput(minRaw);
  final max = parseZoomInput(maxRaw);
  if (min == null || max == null) {
    return (min: null, max: null, error: 'Use positive numbers or fractions like 1/10 and 16.');
  }
  if (min < kMinLimitedZoom - 1e-6 || max > kMaxLimitedZoom + 1e-6) {
    return (min: null, max: null, error: 'Zoom limits must stay inside 1/10× to 16×.');
  }
  final clampedMin = min.clamp(kMinLimitedZoom, kMaxLimitedZoom);
  final clampedMax = max.clamp(kMinLimitedZoom, kMaxLimitedZoom);
  if (clampedMin >= clampedMax - 1e-5) {
    return (min: null, max: null, error: 'Min zoom must be smaller than Max zoom.');
  }
  return (min: clampedMin, max: clampedMax, error: null);
}

/// Shared Min / Max text fields and optional Apply / Reset actions for limited zoom bounds.
class ZoomRangeFields extends StatelessWidget {
  const ZoomRangeFields({
    super.key,
    required this.minController,
    required this.maxController,
    required this.minFieldKey,
    required this.maxFieldKey,
    this.resetButtonKey,
    this.applyButtonKey,
    this.errorKey,
    this.errorText,
    this.onChanged,
    this.onReset,
    this.onApply,
  });

  final TextEditingController minController;
  final TextEditingController maxController;
  final Key minFieldKey;
  final Key maxFieldKey;
  final Key? resetButtonKey;
  final Key? applyButtonKey;
  final Key? errorKey;
  final String? errorText;
  final VoidCallback? onChanged;
  final VoidCallback? onReset;
  final VoidCallback? onApply;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return DefaultTextEditingShortcuts(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: minFieldKey,
                  controller: minController,
                  keyboardType: TextInputType.text,
                  onChanged: (_) => onChanged?.call(),
                  onSubmitted: onApply == null ? null : (_) => onApply!(),
                  decoration: const InputDecoration(
                    labelText: 'Min (≥ 1/10)',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  key: maxFieldKey,
                  controller: maxController,
                  keyboardType: TextInputType.text,
                  onChanged: (_) => onChanged?.call(),
                  onSubmitted: onApply == null ? null : (_) => onApply!(),
                  decoration: const InputDecoration(
                    labelText: 'Max (≤ 16)',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            ],
          ),
          if (errorText != null) ...[
            const SizedBox(height: 6),
            Text(
              errorText!,
              key: errorKey,
              style: TextStyle(fontSize: 12, color: t.danger),
            ),
          ],
          if (onApply != null || onReset != null) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (onReset != null)
                  OutlinedButton(
                    key: resetButtonKey,
                    onPressed: onReset,
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(72, 48),
                      foregroundColor: t.ink,
                      side: BorderSide(color: t.line),
                    ),
                    child: const Text('Reset 1/10–16×'),
                  ),
                if (onApply != null)
                  FilledButton(
                    key: applyButtonKey,
                    onPressed: onApply,
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(72, 48),
                      backgroundColor: t.ink,
                      foregroundColor: t.onInk,
                    ),
                    child: const Text('Apply'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Live zoom-gauge bounds editor inside Canvas Settings -> View for limited-zoom Infinite canvases.
class LiveZoomRangeEditor extends StatefulWidget {
  const LiveZoomRangeEditor({
    super.key,
    required this.minMag,
    required this.maxMag,
    required this.onApply,
  });

  final double minMag;
  final double maxMag;
  final String? Function(double minMag, double maxMag) onApply;

  @override
  State<LiveZoomRangeEditor> createState() => _LiveZoomRangeEditorState();
}

class _LiveZoomRangeEditorState extends State<LiveZoomRangeEditor> {
  late final TextEditingController _minController =
      TextEditingController(text: formatZoomInput(widget.minMag));
  late final TextEditingController _maxController =
      TextEditingController(text: formatZoomInput(widget.maxMag));
  String? _error;

  @override
  void didUpdateWidget(LiveZoomRangeEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.minMag - widget.minMag).abs() > 1e-6) {
      _minController.text = formatZoomInput(widget.minMag);
      _error = null;
    }
    if ((oldWidget.maxMag - widget.maxMag).abs() > 1e-6) {
      _maxController.text = formatZoomInput(widget.maxMag);
      _error = null;
    }
  }

  @override
  void dispose() {
    _minController.dispose();
    _maxController.dispose();
    super.dispose();
  }

  void _apply() {
    final res = validateZoomRange(_minController.text, _maxController.text);
    if (res.error != null || res.min == null || res.max == null) {
      setState(() => _error = res.error);
      return;
    }
    final err = widget.onApply(res.min!, res.max!);
    setState(() {
      _error = err;
      if (err == null) {
        _minController.text = formatZoomInput(res.min!);
        _maxController.text = formatZoomInput(res.max!);
      }
    });
  }

  void _reset() {
    final err = widget.onApply(kMinLimitedZoom, kMaxLimitedZoom);
    setState(() {
      _error = err;
      if (err == null) {
        _minController.text = formatZoomInput(kMinLimitedZoom);
        _maxController.text = formatZoomInput(kMaxLimitedZoom);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: 10),
        Text(
          'Zoom gauge range',
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 2),
        Text(
          'Drag endpoints inside the 1/10× to 16× canvas limit.',
          style: TextStyle(fontSize: 12, color: t.graphite),
        ),
        const SizedBox(height: 8),
        ZoomRangeFields(
          minController: _minController,
          maxController: _maxController,
          minFieldKey: const ValueKey('canvas-zoom-min'),
          maxFieldKey: const ValueKey('canvas-zoom-max'),
          applyButtonKey: const ValueKey('canvas-zoom-apply'),
          resetButtonKey: const ValueKey('canvas-zoom-reset'),
          errorKey: const ValueKey('canvas-zoom-error'),
          errorText: _error,
          onChanged: () {
            if (_error != null) setState(() => _error = null);
          },
          onApply: _apply,
          onReset: _reset,
        ),
      ],
    );
  }
}
