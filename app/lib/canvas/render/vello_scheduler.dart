import 'dart:async';

class VelloScheduler<K> {
  VelloScheduler(this._start, {this.maxActive = 2, this.maxWaiting = 256})
      : assert(maxActive > 0 && maxWaiting >= 0);

  final Future<void> Function(K job) _start;
  final int maxActive;
  final int maxWaiting;
  final _running = <K>{};
  List<K> _waiting = const [];
  bool _closed = false;

  int get running => _running.length;
  int get waiting => _waiting.length;
  Iterable<K> get runningJobs => _running;
  bool isRunning(K job) => _running.contains(job);
  bool get idle => _running.isEmpty && _waiting.isEmpty;

  void want(Iterable<K> jobs) {
    if (_closed) return;
    final next = <K>[];
    final seen = <K>{};
    for (final job in jobs) {
      if (next.length == maxWaiting) break;
      if (_running.contains(job) || !seen.add(job)) continue;
      next.add(job);
    }
    _waiting = next;
    _pump();
  }

  void close() {
    _closed = true;
    _waiting = const [];
  }

  void _pump() {
    var taken = 0;
    while (!_closed && _running.length < maxActive && taken < _waiting.length) {
      final job = _waiting[taken++];
      _running.add(job);
      unawaited(_run(job));
    }
    if (taken > 0) _waiting = _waiting.sublist(taken);
  }

  Future<void> _run(K job) async {
    try {
      await _start(job);
    } finally {
      _running.remove(job);
      _pump();
    }
  }
}
