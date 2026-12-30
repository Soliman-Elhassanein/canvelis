import 'dart:collection';

import 'package:flutter/widgets.dart';

import '../theme/brand.dart' show laserBeam, laserRim, laserCore;

class _RedStroke {
  _RedStroke(this.first) : last = first, path = Path()..moveTo(first.dx, first.dy);

  final Offset first;
  final Path path;
  Offset last;
  Duration? released;
  static const hold = Duration(milliseconds: 300);
  static const fade = Duration(milliseconds: 700);

  double opacity(Duration now) {
    final end = released;
    if (end == null) return 1;
    final elapsed = (now - end - hold).inMicroseconds;
    return 1.0 - (elapsed / fade.inMicroseconds).clamp(0.0, 1.0);
  }
}

class LaserTrail extends ChangeNotifier {
  LaserTrail({this.onSample});

  final void Function(int phase, Offset at)? onSample;
  static const _lifetime = Duration(milliseconds: 320);
  static const _limit = 96;

  final _tail = ListQueue<({Offset at, Duration time})>(_limit);
  Offset? _head;
  Duration _time = Duration.zero;
  Duration? _released;

  final _red = <_RedStroke>[];
  _RedStroke? get _active => _red.isNotEmpty && _red.last.released == null ? _red.last : null;
  bool get _fading => _tail.isNotEmpty || _released != null || _red.firstOrNull?.released != null;

  void start(Offset at, {bool red = false}) {
    if (_active != null) clear();
    if (red) {
      _red.add(_RedStroke(at));
      onSample?.call(8, at);
      notifyListeners();
      return;
    }
    _tail.clear();
    _head = at;
    _released = null;
    onSample?.call(0, at);
    notifyListeners();
  }

  void move(Offset at) {
    if (_active case final stroke?) {
      if (stroke.last == at) return;
      stroke.last = at;
      stroke.path.lineTo(at.dx, at.dy);
      onSample?.call(9, at);
      notifyListeners();
      return;
    }
    final previous = _head;
    if (previous == null || _released != null || previous == at) return;
    final step = at - previous;
    final count = (step.distance / 4).ceil();
    for (var i = count.clamp(1, _limit); i > 0; i--) {
      if (_tail.length == _limit) _tail.removeFirst();
      _tail.add((at: at - step * (i / count), time: _time));
    }
    _head = at;
    onSample?.call(1, at);
    notifyListeners();
  }

  void release() {
    if (_active case final stroke?) {
      stroke.released = _time;
      onSample?.call(10, Offset.zero);
      notifyListeners();
      return;
    }
    if (_head == null || _released != null) return;
    _released = _time;
    onSample?.call(2, Offset.zero);
    notifyListeners();
  }

  void clear() {
    if (_active != null) {
      _red.removeLast();
      onSample?.call(11, Offset.zero);
      notifyListeners();
      return;
    }
    if (_head == null) return;
    onSample?.call(3, Offset.zero);
    _reset();
  }

  void _reset() {
    _head = null;
    _released = null;
    _tail.clear();
    notifyListeners();
  }

  void _advance(Duration delta) {
    _time += delta;
    _red.removeWhere((stroke) => stroke.opacity(_time) == 0);
    while (_tail.isNotEmpty && _time - _tail.first.time >= _lifetime) {
      _tail.removeFirst();
    }
    if (_released case final released? when _time - released >= _lifetime) {
      _reset();
    } else {
      notifyListeners();
    }
  }

  double _strength(Duration time) => 1 - (_time - time).inMicroseconds / _lifetime.inMicroseconds;
}

class LaserOverlay extends StatefulWidget {
  const LaserOverlay({super.key, required this.trail});

  final LaserTrail trail;

  static Widget? replay(List<(int, BigInt, double, double)> samples, BigInt at) {
    if (samples.isEmpty) return null;
    final trail = LaserTrail();
    for (final (phase, time, x, y) in samples) {
      if (time > at) break;
      final age = (at - time).toInt();
      trail._time = Duration(microseconds: -(age * Duration.microsecondsPerSecond ~/ 48000));
      switch (phase) {
        case 0:
          trail.start(Offset(x, y));
        case 8:
          trail.start(Offset(x, y), red: true);
        case 1:
        case 9:
          trail.move(Offset(x, y));
        case 2:
        case 10:
          trail.release();
        case 3:
        case 11:
          trail.clear();
      }
    }
    trail._advance(-trail._time);
    return trail._head == null && trail._red.isEmpty ? null : _paint(trail);
  }

  static Widget _paint(LaserTrail trail) => IgnorePointer(
    child: RepaintBoundary(child: CustomPaint(painter: _LaserPainter(trail))),
  );

  @override
  State<LaserOverlay> createState() => _LaserOverlayState();
}

class _LaserOverlayState extends State<LaserOverlay> with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(vsync: this, duration: LaserTrail._lifetime)..addListener(_tick);
  Duration _previous = Duration.zero;

  @override
  void initState() {
    super.initState();
    widget.trail.addListener(_sync);
    _sync();
  }

  @override
  void didUpdateWidget(LaserOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.trail == widget.trail) return;
    oldWidget.trail.removeListener(_sync);
    widget.trail.addListener(_sync);
    _sync();
  }

  void _sync() {
    if (!widget.trail._fading) {
      _animation.stop();
    } else if (!_animation.isAnimating) {
      _previous = Duration.zero;
      _animation.repeat();
    }
  }

  void _tick() {
    final elapsed = _animation.lastElapsedDuration!;
    final delta = elapsed - _previous;
    _previous = elapsed;
    widget.trail._advance(delta);
  }

  @override
  void dispose() {
    widget.trail.removeListener(_sync);
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LaserOverlay._paint(widget.trail);
}

class _LaserPainter extends CustomPainter {
  _LaserPainter(this.trail) : super(repaint: trail);

  final LaserTrail trail;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 6;
    for (final stroke in trail._red) {
      paint.color = laserBeam.withAlpha((255 * stroke.opacity(trail._time)).round());
      if (stroke.path.getBounds().size == Size.zero) {
        paint.style = PaintingStyle.fill;
        canvas.drawCircle(stroke.first, 3, paint);
      } else {
        paint.style = PaintingStyle.stroke;
        canvas.drawPath(stroke.path, paint);
      }
    }
    final head = trail._head;
    if (head == null) return;
    final tail = trail._tail;
    for (var i = 0; i < tail.length;) {
      final first = tail.elementAt(i);
      final path = Path()..moveTo(first.at.dx, first.at.dy);
      do {
        final next = ++i == tail.length ? head : tail.elementAt(i).at;
        path.lineTo(next.dx, next.dy);
      } while (i < tail.length && tail.elementAt(i).time == first.time);
      final strength = trail._strength(first.time);
      paint
        ..style = PaintingStyle.stroke
        ..color = laserBeam.withValues(alpha: 0.9 * strength)
        ..strokeWidth = 0.5 + 5 * strength;
      canvas.drawPath(path, paint);
    }
    paint.style = PaintingStyle.fill;
    final opacity = trail._strength(trail._released ?? trail._time);
    paint.color = laserBeam.withAlpha((68 * opacity).round());
    canvas.drawCircle(head, 11, paint);
    paint.color = laserRim.withValues(alpha: opacity);
    canvas.drawCircle(head, 7, paint);
    paint.color = laserBeam.withValues(alpha: opacity);
    canvas.drawCircle(head, 6, paint);
    paint.color = laserCore.withValues(alpha: opacity);
    canvas.drawCircle(head, 3, paint);
  }

  @override
  bool shouldRepaint(_LaserPainter oldDelegate) => oldDelegate.trail != trail;
}
