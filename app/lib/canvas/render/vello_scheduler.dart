import 'dart:async';

enum Urgency { inView, nearView, save, later }

class WorkOrder {
  WorkOrder({bool Function()? penDown, this.longestWait = const Duration(seconds: 10)}) : _penDown = penDown ?? _penUp;

  static bool _penUp() => false;

  final bool Function() _penDown;
  final Duration longestWait;
  final _lanes = <VelloScheduler<Object?>>[];
  Timer? _overdue;
  bool _starting = false;
  bool _again = false;

  void start() {
    if (_starting) {
      _again = true;
      return;
    }
    _starting = true;
    try {
      do {
        _again = false;
        _startInOrder();
      } while (_again);
    } finally {
      _starting = false;
    }
    if (!_lanes.any((lane) => lane._ready)) {
      _overdue?.cancel();
      _overdue = null;
    } else {
      _overdue ??= Timer(longestWait, () {
        _overdue = null;
        Urgency.values.forEach(_startAll);
        start();
      });
    }
  }

  void _startInOrder() {
    _startAll(Urgency.inView);
    if (_penDown()) return;
    _startAll(Urgency.save);
    for (final (drawnFirst, next) in [(Urgency.inView, Urgency.nearView), (Urgency.nearView, Urgency.later)]) {
      if (_lanes.any((lane) => lane._waits(drawnFirst))) return;
      _startAll(next);
    }
  }

  void _startAll(Urgency urgency) {
    for (final lane in _lanes.toList()) {
      lane._startAll(urgency);
    }
  }
}

class VelloScheduler<K> {
  VelloScheduler(this._order, this._start, {this.maxActive = 2, this.maxWaiting = 256})
      : assert(maxActive > 0 && maxWaiting >= 0) {
    _order._lanes.add(this);
  }

  final WorkOrder _order;
  final Future<void> Function(K job) _start;
  final int maxActive;
  final int maxWaiting;
  final _running = <K>{};
  var _waiting = <(Urgency, K)>[];
  bool _closed = false;

  int get running => _running.length;
  int get waiting => _waiting.length;
  Iterable<K> get runningJobs => _running;
  bool isRunning(K job) => _running.contains(job);
  bool get idle => _running.isEmpty && _waiting.isEmpty;

  bool get _ready => _waiting.isNotEmpty && _running.length < maxActive;
  bool _waits(Urgency urgency) => _waiting.any((job) => job.$1 == urgency);

  void want(Iterable<K> inView, {Iterable<K> near = const [], Iterable<K> save = const [], Iterable<K> later = const []}) {
    if (_closed) return;
    final next = <(Urgency, K)>[];
    final seen = <K>{};
    for (final (urgency, jobs) in [
      (Urgency.inView, inView),
      (Urgency.nearView, near),
      (Urgency.save, save),
      (Urgency.later, later),
    ]) {
      for (final job in jobs) {
        if (next.length == maxWaiting) break;
        if (!_running.contains(job) && seen.add(job)) next.add((urgency, job));
      }
    }
    _waiting = next;
    _order.start();
  }

  void close() {
    _closed = true;
    _waiting = [];
    _order._lanes.remove(this);
    _order.start();
  }

  void _startAll(Urgency urgency) {
    while (_running.length < maxActive) {
      final at = _waiting.indexWhere((job) => job.$1 == urgency);
      if (at < 0) return;
      final (_, job) = _waiting.removeAt(at);
      _running.add(job);
      unawaited(_run(urgency, job));
    }
  }

  Future<void> _run(Urgency urgency, K job) async {
    try {
      if (urgency == Urgency.save || urgency == Urgency.later) await Future<void>.value();
      if (!_closed) await _start(job);
    } finally {
      _running.remove(job);
      _order.start();
    }
  }
}
