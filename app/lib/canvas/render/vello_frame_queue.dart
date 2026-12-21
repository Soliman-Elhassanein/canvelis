import 'dart:async';

class VelloFrameQueue<Request extends Object, Result extends Object> {
  VelloFrameQueue(
    this.render, {
    required this.publish,
    required this.releaseRequest,
    required this.releaseResult,
    required this.equivalent,
    this.failed,
  });

  final Future<Result?> Function(Request) render;
  final void Function(Request, Result) publish;
  final void Function(Request) releaseRequest;
  final void Function(Result) releaseResult;
  final bool Function(Request, Request) equivalent;
  final void Function(Request)? failed;

  Request? _running;
  Request? _pending;
  int _epoch = 0;
  int _runningEpoch = -1;
  bool _disposed = false;
  final _idleWaiters = <Completer<void>>[];

  bool get pending => _running != null || _pending != null;

  Future<void> get whenIdle {
    if (!pending) return Future<void>.value();
    final done = Completer<void>();
    _idleWaiters.add(done);
    return done.future;
  }

  void submit(Request request) {
    final running = _running;
    final pending = _pending;
    if (_disposed || (pending != null && equivalent(pending, request))) {
      releaseRequest(request);
      return;
    }
    if (pending != null) releaseRequest(pending);
    _pending = null;
    if (running != null && _runningEpoch == _epoch && equivalent(running, request)) {
      releaseRequest(request);
      return;
    }
    _pending = request;
    _start();
  }

  void invalidate() {
    _epoch++;
    if (_pending case final pending?) releaseRequest(pending);
    _pending = null;
    _notifyIdle();
  }

  void _start() {
    if (_running != null || _disposed || _pending == null) return;
    final request = _pending!;
    _pending = null;
    _running = request;
    _runningEpoch = _epoch;
    unawaited(_run(request, _epoch));
  }

  Future<void> _run(Request request, int epoch) async {
    try {
      Result? result;
      try {
        result = await render(request);
      } on Object {
        result = null;
      }
      if (result != null) {
        if (_disposed || epoch != _epoch) {
          releaseResult(result);
        } else {
          publish(request, result);
        }
      } else if (!_disposed && epoch == _epoch) {
        failed?.call(request);
      }
    } finally {
      releaseRequest(request);
      _running = null;
      _start();
      _notifyIdle();
    }
  }

  void dispose() {
    _disposed = true;
    invalidate();
  }

  void _notifyIdle() {
    if (pending) return;
    for (final waiter in _idleWaiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _idleWaiters.clear();
  }
}
