import 'package:canvelis/canvas/app/ports.dart';

import 'noted_engine.dart';

/// A [CanvasEngine] without Rust: it notes each call into [log] and answers from [script].
///
/// The n-th call gets the answer written on the n-th script line when that line spells the same
/// call, so a recorded sequence replays with the answers the real engine gave. Other calls get
/// false, 0, zero or null.
class FakeEngine extends NotedEngine {
  final log = <String>[];
  List<String> script = const [];

  /// Set while a presenter paints: any call then fails, as the controller never calls the engine
  /// from a paint.
  bool painting = false;

  /// Starts a new step answering from [lines].
  void reset([List<String> lines = const []]) {
    log.clear();
    script = lines;
  }

  @override
  T answer<T>(String call, T Function(CanvasEngine engine) run, {bool query = false}) {
    if (painting) throw StateError('$call while painting');
    final line = log.length < script.length ? script[log.length] : null;
    final text = line != null && line.startsWith('$call -> ') ? line.substring(call.length + 4) : null;
    final Object? result = switch ('$T') {
      'bool' => text == 'true',
      'int' => int.parse(text ?? '0'),
      'BigInt' => BigInt.parse(text ?? '0'),
      'int?' => text == null || text == 'null' ? null : int.parse(text),
      'String?' => text == null || text == 'null' ? null : text,
      _ => null,
    };
    log.add(spellAnswer(call, result));
    return result as T;
  }
}
