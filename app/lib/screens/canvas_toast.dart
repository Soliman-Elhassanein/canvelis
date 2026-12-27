import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/brand.dart';

typedef ShowCanvasToast = void Function(
  String message, {
  String? actionLabel,
  VoidCallback? onAction,
});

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
    this.persistent = false,
    this.waitForSave = false,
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

  final bool progress;
  final bool persistent;
  final bool waitForSave;

  bool get hasAction => actionLabel != null && onAction != null;

  @override
  State<CanvasToast> createState() => _CanvasToastState();
}

class _CanvasToastState extends State<CanvasToast> {
  Timer? _timer;
  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = ModalRoute.isCurrentOf(context) ?? true;
    if (visible == _visible) return;
    _visible = visible;
    _scheduleDismiss();
  }

  @override
  void didUpdateWidget(CanvasToast oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.token != widget.token ||
        oldWidget.message != widget.message ||
        oldWidget.actionLabel != widget.actionLabel ||
        oldWidget.duration != widget.duration ||
        oldWidget.persistent != widget.persistent ||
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
    if (!_visible || widget.progress || widget.persistent) return;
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
    if (!widget.waitForSave) widget.onDismiss();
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
          shadowColor: t.shadow.withValues(alpha: 0.3),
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
                      overlayColor: t.onInk,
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
                    style: IconButton.styleFrom(overlayColor: t.onInk),
                    tooltip: 'Dismiss',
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
      color: color,
      backgroundColor: color.withValues(alpha: 0.25),
    );
  }
}

class CanvasToasts extends ChangeNotifier {
  bool _disposed = false;
  CanvasToast? _current;
  CanvasToast? _saveFailure;
  final _updates = <CanvasToast>[];

  CanvasToast? get shown => _current ?? _saveFailure;

  void show(String message, {String? actionLabel, VoidCallback? onAction, bool progress = false,
      Duration? duration, bool persistent = false, bool enqueue = false}) {
    if (_disposed) return;
    final toast = CanvasToast(
      key: const ValueKey('canvas-toast'),
      token: Object(),
      message: message,
      actionLabel: actionLabel,
      onAction: onAction,
      progress: progress,
      duration: duration,
      persistent: persistent,
      onDismiss: hide,
    );
    if (enqueue && _current != null) {
      _updates.add(toast);
      return;
    }
    _current = toast;
    notifyListeners();
  }

  void saveFailed(VoidCallback retry, {String? copyMessage}) {
    if (_disposed) return;
    _saveFailure = CanvasToast(
      key: const ValueKey('canvas-toast'),
      message: copyMessage ?? "Couldn't save your ink. We'll try again on your next edit.",
      actionLabel: copyMessage != null ? 'Save a copy' : 'Try again',
      onAction: retry,
      persistent: true,
      waitForSave: true,
      onDismiss: clearSaveFailure,
    );
    notifyListeners();
  }

  void clearSaveFailure() {
    if (_disposed || _saveFailure == null) return;
    _saveFailure = null;
    notifyListeners();
  }

  void hide() {
    if (_disposed || _current == null) return;
    _current = _updates.isEmpty ? null : _updates.removeAt(0);
    notifyListeners();
  }

  void hideProgress() {
    if (_current?.progress ?? false) hide();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class PageToastArea extends StatelessWidget {
  const PageToastArea({super.key, required this.toasts, required this.child});

  final CanvasToasts toasts;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      child,
      Positioned(
        top: 8,
        left: 8,
        right: 8,
        child: ListenableBuilder(
          listenable: toasts,
          builder: (context, _) => Align(alignment: AlignmentDirectional.topStart, child: toasts.shown),
        ),
      ),
    ],
  );
}
