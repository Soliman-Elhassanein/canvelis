import 'dart:convert';
import 'dart:io';

/// Where the engine call sequences recorded from the canvas screen live.
const sequencesDir = 'test/fixtures/controller_sequences';

/// One user action on the canvas screen and the engine calls it made, in order. Calls are spelled as
/// in `noted_engine.dart`; `autosave.*` lines are the screen's autosave calls in the same order.
class SequenceStep {
  SequenceStep(this.action, this.args, this.calls);

  factory SequenceStep.fromJson(Map<String, Object?> json) => SequenceStep(json['action']! as String,
      (json['args'] as Map<String, Object?>?) ?? const {}, [...(json['calls']! as List).cast<String>()]);

  final String action;
  final Map<String, Object?> args;
  final List<String> calls;

  Map<String, Object?> toJson() => {'action': action, if (args.isNotEmpty) 'args': args, 'calls': calls};
}

/// The steps of one recorded scenario.
class Sequence {
  Sequence([List<SequenceStep>? steps]) : steps = steps ?? [];

  final List<SequenceStep> steps;

  /// Starts a step; calls from here until the next step belong to it.
  void step(String action, [Map<String, Object?> args = const {}]) => steps.add(SequenceStep(action, args, []));

  void add(String line) {
    if (steps.isEmpty) throw StateError('call "$line" before the first step');
    steps.last.calls.add(line);
  }

  static File file(String scenario) => File('$sequencesDir/$scenario.json');

  static Sequence read(String scenario) {
    final json = jsonDecode(file(scenario).readAsStringSync()) as Map<String, Object?>;
    return Sequence([for (final step in json['steps']! as List) SequenceStep.fromJson(step as Map<String, Object?>)]);
  }

  void write(String scenario, String provenance) {
    file(scenario).writeAsStringSync('${const JsonEncoder.withIndent('  ').convert({
      'provenance': provenance,
      'steps': [for (final step in steps) step.toJson()],
    })}\n');
  }
}
