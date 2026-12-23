import 'dart:async';
import 'dart:isolate';

import 'pdf_engine.dart';

class PdfJobDropped implements Exception {
  const PdfJobDropped();
}

class _Job {
  _Job(this.work, this.wanted, this.done);

  final Object? Function() work;
  final bool Function()? wanted;
  final Completer<Object?> done;
}

typedef _Reply = ({Object? value, Object? error, StackTrace? stack});

class PdfWorker {
  PdfWorker._();

  static final shared = PdfWorker._();

  final _urgent = <_Job>[];
  final _patient = <_Job>[];
  SendPort? _isolate;
  bool _busy = false;

  Future<T> run<T>(T Function() work, {bool patient = false, bool Function()? wanted}) async {
    final job = _Job(work, wanted, Completer());
    (patient ? _patient : _urgent).add(job);
    if (!_busy) unawaited(_drain());
    return await job.done.future as T;
  }

  Future<void> _drain() async {
    _busy = true;
    while (_urgent.isNotEmpty || _patient.isNotEmpty) {
      final job = (_urgent.isNotEmpty ? _urgent : _patient).removeAt(0);
      if (job.wanted?.call() == false) {
        job.done.completeError(const PdfJobDropped());
        continue;
      }
      try {
        final reply = await _ask(job.work);
        if (reply.error case final error?) {
          job.done.completeError(error, reply.stack);
        } else {
          job.done.complete(reply.value);
        }
      } catch (error, stack) {
        job.done.completeError(error, stack);
      }
    }
    _busy = false;
  }

  Future<_Reply> _ask(Object? Function() work) async {
    final isolate = _isolate ??= await _start();
    final answer = RawReceivePort();
    final reply = Completer<_Reply>();
    answer.handler = (Object? message) {
      answer.close();
      reply.complete(message! as _Reply);
    };
    try {
      isolate.send((work, answer.sendPort));
    } catch (_) {
      answer.close();
      rethrow;
    }
    return reply.future;
  }

  static Future<SendPort> _start() async {
    final ready = ReceivePort();
    await Isolate.spawn(_serve, (ready.sendPort, pdfiumPath), debugName: 'pdf');
    return await ready.first as SendPort;
  }

  static void _serve((SendPort, String?) start) {
    final (ready, library) = start;
    pdfiumPath = library;
    final jobs = ReceivePort();
    jobs.listen((message) {
      final (Object? Function() work, SendPort answer) = message as (Object? Function(), SendPort);
      _Reply reply;
      try {
        reply = (value: work(), error: null, stack: null);
      } catch (error, stack) {
        reply = (value: null, error: error, stack: stack);
      }
      try {
        answer.send(reply);
      } catch (error, stack) {
        answer.send((value: null, error: '$error', stack: stack));
      }
    });
    ready.send(jobs.sendPort);
  }
}
