import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/brand.dart';

/// Displays a transient notification at the top-left of the canvas.
typedef ShowCanvasToast = void Function(
  String message, {
  String? actionLabel,
  VoidCallback? onAction,
});

/// Compact floating toast positioned below the canvas's top-left Back/Title pill.
class CanvasToast extends StatefulWidget {
  const CanvasToast({
    super.key,
    required this.message,
    required this.onDismiss,
    this.actionLabel,
    this.onAction,
    this.token,
    this.duration,
    this.progress = false,
  });

  static const double maxWidth = 360.0;
  static const Duration defaultDuration = Duration(seconds: 4);
  static const Duration actionDuration = Duration(seconds: 6);

  final String message;
  final VoidCallback onDismiss;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Object? token;
  final Duration? duration;

  /// Shows a progress bar and stays until replaced; no Dismiss button.
  final bool progress;

  bool get hasAction => actionLabel != null && onAction != null;

  @override
  State<CanvasToast> createState() => _CanvasToastState();
}

class _CanvasToastState extends State<CanvasToast> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _scheduleDismiss();
  }

  @override
  void didUpdateWidget(CanvasToast oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.token != widget.token ||
        oldWidget.message != widget.message ||
        oldWidget.actionLabel != widget.actionLabel ||
        oldWidget.duration != widget.duration ||
        oldWidget.progress != widget.progress) {
      _scheduleDismiss();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _scheduleDismiss() {
    _timer?.cancel();
    if (widget.progress) return;
    final timeout = widget.duration ??
        (widget.hasAction ? CanvasToast.actionDuration : CanvasToast.defaultDuration);
    _timer = Timer(timeout, () {
      if (mounted) widget.onDismiss();
    });
  }

  void _dismiss() {
    _timer?.cancel();
    widget.onDismiss();
  }

  void _triggerAction() {
    _timer?.cancel();
    widget.onDismiss();
    widget.onAction!();
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Semantics(
      liveRegion: true,
      container: true,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: CanvasToast.maxWidth),
        child: Material(
          color: t.ink,
          elevation: 4,
          shadowColor: Colors.black.withValues(alpha: 0.3),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: t.line.withValues(alpha: 0.2)),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 14, end: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          widget.message,
                          style: TextStyle(
                            color: t.onInk,
                            fontSize: 13,
                            height: 1.35,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        if (widget.progress) ...[
                          const SizedBox(height: 6),
                          _ProgressBar(color: t.onInk),
                        ],
                      ],
                    ),
                  ),
                ),
                if (widget.hasAction) ...[
                  const SizedBox(width: 4),
                  TextButton(
                    key: const ValueKey('canvas-toast-action'),
                    style: TextButton.styleFrom(
                      foregroundColor: t.onInk,
                      minimumSize: const Size(48, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: _triggerAction,
                    child: Text(
                      widget.actionLabel!,
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
                if (!widget.progress)
                  IconButton(
                    key: const ValueKey('canvas-toast-dismiss'),
                    tooltip: 'Dismiss',
                    style: IconButton.styleFrom(
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(48, 48),
                    ),
                    icon: Icon(
                      Icons.close,
                      size: 18,
                      color: t.onInk,
                      semanticLabel: 'Dismiss',
                    ),
                    onPressed: _dismiss,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The toast's thin running bar; it stands still at 60% when motion is reduced.
class _ProgressBar extends StatelessWidget {
  const _ProgressBar({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    return LinearProgressIndicator(
      key: const ValueKey('canvas-toast-progress'),
      value: still ? 1 : null,
      minHeight: 4,
      borderRadius: BorderRadius.circular(2),
      color: still ? color.withValues(alpha: 0.6) : color,
      backgroundColor: color.withValues(alpha: 0.25),
    );
  }
}

/// The one toast a canvas shows; each new one replaces it. Listeners rebuild when it changes.
/// Once disposed, as when the canvas closed during an image add, new toasts are dropped.
class CanvasToasts extends ChangeNotifier {
  int _nextId = 0;
  bool _disposed = false;
  ({int id, String message, String? actionLabel, VoidCallback? onAction, bool progress, Duration? duration})?
      _current;

  void show(String message, {String? actionLabel, VoidCallback? onAction, bool progress = false,
      Duration? duration}) {
    if (_disposed) return;
    _current = (
      id: _nextId++,
      message: message,
      actionLabel: actionLabel,
      onAction: onAction,
      progress: progress,
      duration: duration,
    );
    notifyListeners();
  }

  void hide() {
    if (_disposed || _current == null) return;
    _current = null;
    notifyListeners();
  }

  /// Takes down the toast when it shows progress.
  void hideProgress() {
    if (_current?.progress ?? false) hide();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// The toast showing now, or null.
  Widget? get shown => switch (_current) {
    final toast? => CanvasToast(
        key: const ValueKey('canvas-toast'),
        token: toast.id,
        message: toast.message,
        actionLabel: toast.actionLabel,
        onAction: toast.onAction,
        progress: toast.progress,
        duration: toast.duration,
        onDismiss: hide,
      ),
    null => null,
  };
}
