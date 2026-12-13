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
        oldWidget.duration != widget.duration) {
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
                    child: Text(
                      widget.message,
                      style: TextStyle(
                        color: t.onInk,
                        fontSize: 13,
                        height: 1.35,
                        fontWeight: FontWeight.w500,
                      ),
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
