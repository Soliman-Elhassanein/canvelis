import 'package:canvelis/canvas/app/ports.dart';

import 'noted_engine.dart';

class FakeEngine extends NotedEngine {
  final log = <String>[];
  List<String> script = const [];

  bool painting = false;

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
