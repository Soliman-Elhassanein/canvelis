import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../src/rust/api.dart' show AudioMode;
import '../theme/brand.dart';

const _devices = {PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.trackpad, PointerDeviceKind.stylus};

class RecorderBox extends StatelessWidget {
  const RecorderBox({
    super.key, required this.id, required this.mode, required this.samples,
    required this.length, required this.missing, required this.onRecord, required this.onMain,
    required this.onSeek, required this.onImport, required this.onKeep,
  });

  final int id;
  final AudioMode mode;
  final BigInt samples;
  final BigInt length;
  final bool missing;
  final VoidCallback onImport;
  final VoidCallback? onKeep;
  final VoidCallback onRecord;
  final VoidCallback onMain;
  final ValueChanged<BigInt> onSeek;

  @override
  Widget build(BuildContext context) {
    final theme = BrandTokens.of(context);
    final recording = mode == AudioMode.recording;
    final playing = mode == AudioMode.playing;
    final ready = !missing && length > BigInt.zero;
    final main = recording ? 'Stop' : playing ? 'Pause' : 'Play';
    String time(BigInt count) {
      final seconds = count ~/ BigInt.from(48000);
      return '${seconds ~/ BigInt.from(60)}:${(seconds % BigInt.from(60)).toString().padLeft(2, '0')}';
    }
    final elapsed = time(samples);
    final duration = time(length);
    final progress = ready ? (samples / length).clamp(0.0, 1.0) : 0.0;
    void seek(double x) => onSeek(BigInt.from((length.toDouble() * x.clamp(0.0, 1.0)).round()));
    Widget button(String label, VoidCallback? tap, Widget child) => Semantics(
      button: true, label: label, onTap: tap, enabled: tap != null,
      child: CallbackShortcuts(
        bindings: {if (tap != null) ...{
          const SingleActivator(LogicalKeyboardKey.enter): tap,
          const SingleActivator(LogicalKeyboardKey.space): tap,
        }},
        child: Focus(
          canRequestFocus: tap != null,
          child: Builder(builder: (context) => MouseRegion(
            cursor: tap == null ? SystemMouseCursors.basic : SystemMouseCursors.click,
            child: GestureDetector(
              key: ValueKey('recorder-${label.toLowerCase()}-$id'),
              supportedDevices: _devices,
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: tap,
              child: DecoratedBox(
                decoration: BoxDecoration(shape: BoxShape.circle,
                    border: Focus.of(context).hasFocus ? Border.all(color: Theme.of(context).colorScheme.primary, width: 2) : null),
                child: Center(child: child),
              ),
            ),
          )),
        ),
      ),
    );
    Widget circle(IconData icon, double size, Color fill, Color ink) => Container(
      width: size, height: size,
      decoration: BoxDecoration(shape: BoxShape.circle, color: fill),
      child: Icon(icon, color: ink, size: 17),
    );
    final timeStyle = TextStyle(color: theme.ink, fontWeight: FontWeight.w600, fontSize: 10.5,
        fontFeatures: const [FontFeature.tabularFigures()]);
    final empty = !recording && !ready && !missing;
    Widget action(String label, bool replace) => Expanded(child: TextButton(
      onPressed: replace ? onRecord : onKeep,
      style: TextButton.styleFrom(
        backgroundColor: replace ? theme.danger : theme.hover,
        foregroundColor: replace ? theme.onDanger : theme.ink,
        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 9),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 11, fontWeight: FontWeight.w600),
      ),
      child: Text(label),
    ));
    final controls = onKeep != null ? RawGestureDetector(
      gestures: {
        EagerGestureRecognizer: GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
          () => EagerGestureRecognizer(supportedDevices: const {PointerDeviceKind.invertedStylus}),
          (_) {},
        ),
      },
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          action('Keep original', false), const SizedBox(width: 6), action('Replace audio', true),
        ]),
      ),
    ) : Row(children: [
      if (empty) ...[
        SizedBox(width: 94, child: button('Record', onRecord, FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(width: 8),
          circle(Icons.mic_none, 30, theme.danger, theme.onDanger),
          const SizedBox(width: 8),
          Text('Record', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: theme.ink)),
        ])))),
        Expanded(child: IgnorePointer(child: CustomPaint(size: const Size.fromHeight(4), painter: _Track(theme.edge)))),
        SizedBox(width: 90, child: button('Import', onImport, FittedBox(fit: BoxFit.scaleDown, child: DecoratedBox(
          decoration: BoxDecoration(color: theme.hover, borderRadius: BorderRadius.circular(20)),
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.file_upload_outlined, size: 15, color: theme.ink),
              const SizedBox(width: 5),
              Text('Import', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: theme.ink)),
            ]),
          ),
        )))),
      ] else ...[
        if (!missing) SizedBox(width: 46, child: button(main, recording || ready ? onMain : null,
          circle(recording ? Icons.stop_rounded : playing ? Icons.pause : Icons.play_arrow,
              30, recording ? theme.danger : theme.ink, recording ? theme.onDanger : theme.onInk))),
        if (recording || missing)
          Expanded(child: IgnorePointer(child: Center(child: Text(recording ? 'Recording…' : 'Sound file missing',
            style: TextStyle(color: theme.danger, fontSize: 12, fontWeight: FontWeight.w600)))))
        else
          Expanded(child: LayoutBuilder(builder: (context, constraints) => Semantics(
            label: 'Move through recording, $elapsed / $duration', slider: true,
            onIncrease: () => seek(progress + .05),
            onDecrease: () => seek(progress - .05),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.arrowLeft): () => seek(progress - .05),
                const SingleActivator(LogicalKeyboardKey.arrowRight): () => seek(progress + .05),
              },
              child: Focus(child: Builder(builder: (context) => GestureDetector(
                key: ValueKey('recorder-seek-$id'), supportedDevices: _devices, behavior: HitTestBehavior.opaque,
                onTapUp: (e) => seek(e.localPosition.dx / constraints.maxWidth),
                onHorizontalDragStart: (e) => seek(e.localPosition.dx / constraints.maxWidth),
                onHorizontalDragUpdate: (e) => seek(e.localPosition.dx / constraints.maxWidth),
                child: DecoratedBox(
                  decoration: BoxDecoration(border: Focus.of(context).hasFocus ? Border.all(color: theme.accent) : null),
                  child: CustomPaint(size: Size.infinite, painter: _Track(theme.line, active: theme.accent, progress: progress)),
                ),
              ))),
            ),
          ))),
        if (!missing) IgnorePointer(child: Container(
          margin: EdgeInsets.only(left: 8, right: recording ? 12 : 0),
          constraints: BoxConstraints(maxWidth: recording ? 50 : 86),
          child: FittedBox(fit: BoxFit.scaleDown, child: Text.rich(TextSpan(
            text: elapsed, style: timeStyle,
            children: [
              if (!recording) TextSpan(text: ' / $duration',
                style: TextStyle(color: theme.graphite, fontWeight: FontWeight.w400)),
            ],
          ))),
        )),
        if (!recording) SizedBox(width: 42, child: button('Record', onRecord,
          circle(Icons.mic_none, 26, theme.danger.withValues(alpha: .1), theme.danger))),
      ],
    ]);
    return FittedBox(fit: BoxFit.fill, child: SizedBox(
      width: 260, height: 44,
      child: Stack(fit: StackFit.expand, children: [
        IgnorePointer(child: DecoratedBox(decoration: BoxDecoration(
          color: theme.surface, borderRadius: BorderRadius.circular(14), border: Border.all(color: theme.line),
        ))),
        Padding(padding: const EdgeInsets.all(1), child: MediaQuery.withNoTextScaling(child: controls)),
      ]),
    ));
  }
}

class _Track extends CustomPainter {
  const _Track(this.base, {this.active, this.progress = 0});

  final Color base;
  final Color? active;
  final double progress;

  static const heights = [4, 8, 13, 7, 16, 23, 12, 6, 9, 17, 24, 16, 8, 4, 9, 13, 7, 12, 19, 15, 8, 4, 7, 12, 8, 5, 3];

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = base;
    if (active == null) {
      for (var x = 4.0; x < size.width; x += 8) {
        canvas.drawCircle(Offset(x, size.height / 2), 1.4, paint);
      }
      return;
    }
    final step = size.width / heights.length;
    for (var i = 0; i < heights.length; i++) {
      final bar = Rect.fromCenter(center: Offset((i + .5) * step, size.height / 2),
          width: step * .56, height: heights[i].toDouble());
      canvas.drawRRect(RRect.fromRectAndRadius(bar, const Radius.circular(4)),
          paint..color = i / heights.length < progress ? active! : base);
    }
  }

  @override
  bool shouldRepaint(_Track old) => old.progress != progress || old.base != base || old.active != active;
}
