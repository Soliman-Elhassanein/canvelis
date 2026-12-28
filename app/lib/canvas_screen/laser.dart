import 'dart:collection';

import 'package:flutter/widgets.dart';

class LaserTrail extends ChangeNotifier {
  static const _lifetime = Duration(milliseconds: 320);
  static const _limit = 96;

  final _tail = ListQueue<({Offset at, Duration time})>(_limit);
  Offset? _head;
  Duration _time = Duration.zero;
  Duration? _released;

  bool get _fading => _tail.isNotEmpty || _released != null;

  void start(Offset at) {
    _tail.clear();
    _head = at;
    _released = null;
    notifyListeners();
  }

  void move(Offset at) {
    final previous = _head;
    if (previous == null || _released != null || previous == at) return;
    final step = at - previous;
    final count = (step.distance / 4).ceil();
    for (var i = count.clamp(1, _limit); i > 0; i--) {
      if (_tail.length == _limit) _tail.removeFirst();
      _tail.add((at: at - step * (i / count), time: _time));
    }
    _head = at;
    notifyListeners();
  }

  void release() {
    if (_head == null || _released != null) return;
    _released = _time;
    notifyListeners();
  }

  void clear() {
    if (_head == null) return;
    _head = null;
    _released = null;
    _tail.clear();
    notifyListeners();
  }

  void _advance(Duration delta) {
    _time += delta;
    while (_tail.isNotEmpty && _time - _tail.first.time >= _lifetime) {
      _tail.removeFirst();
    }
    if (_released case final released? when _time - released >= _lifetime) {
      clear();
    } else {
      notifyListeners();
    }
  }

  double _strength(Duration time) => 1 - (_time - time).inMicroseconds / _lifetime.inMicroseconds;
}

class LaserOverlay extends StatefulWidget {
  const LaserOverlay({super.key, required this.trail});

  final LaserTrail trail;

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
  Widget build(BuildContext context) => IgnorePointer(
    child: RepaintBoundary(child: CustomPaint(painter: _LaserPainter(widget.trail))),
  );
}

class _LaserPainter extends CustomPainter {
  _LaserPainter(this.trail) : super(repaint: trail);

  final LaserTrail trail;

  @override
  void paint(Canvas canvas, Size size) {
    final head = trail._head;
    if (head == null) return;
    final paint = Paint()..strokeCap = StrokeCap.round;
    final tail = trail._tail;
    var index = 0;
    for (final sample in tail) {
      final next = ++index == tail.length ? head : tail.elementAt(index).at;
      final taper = index / tail.length;
      final strength = trail._strength(sample.time) * (0.1 + 0.9 * taper);
      paint
        ..color = const Color(0xFFFF1639).withValues(alpha: 0.9 * strength)
        ..strokeWidth = 0.5 + 5 * strength;
      canvas.drawLine(sample.at, next, paint);
    }
    final opacity = trail._strength(trail._released ?? trail._time);
    paint.color = const Color(0xFFFF1639).withAlpha((68 * opacity).round());
    canvas.drawCircle(head, 11, paint);
    paint.color = const Color(0xFFC00020).withValues(alpha: opacity);
    canvas.drawCircle(head, 7, paint);
    paint.color = const Color(0xFFFF1639).withValues(alpha: opacity);
    canvas.drawCircle(head, 6, paint);
    paint.color = const Color(0xFFFFFFFF).withValues(alpha: opacity);
    canvas.drawCircle(head, 3, paint);
  }

  @override
  bool shouldRepaint(_LaserPainter oldDelegate) => oldDelegate.trail != trail;
}
