import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/canvas_core_benchmark.dart';

void main() {
  test('handwriting runs only at 10k while both scenes retain camera operations', () {
    expect(benchmarkCases(0, ''), {
      10000: [Operation.draw, Operation.pan, Operation.zoom],
      100000: [Operation.pan, Operation.zoom],
    });
    expect(benchmarkCases(0, 'draw'), {10000: [Operation.draw]});
    expect(benchmarkCases(10000, 'draw'), {10000: [Operation.draw]});
    expect(benchmarkCases(100000, ''), {100000: [Operation.pan, Operation.zoom]});
    expect(benchmarkCases(100000, 'pan'), {100000: [Operation.pan]});
    expect(() => benchmarkCases(100000, 'draw'), throwsArgumentError);
    expect(() => benchmarkCases(1, ''), throwsArgumentError);
    expect(() => benchmarkCases(0, 'unknown'), throwsArgumentError);
  });

  test('stress keeps drag timing without either handwriting phase', () {
    const all = ['no-input redraw', 'pen', 'drag', 'pen after clone'];
    expect(steadyInkPhases(10000), all);
    expect(steadyInkPhases(null), all);
    expect(steadyInkPhases(100000), ['no-input redraw', 'drag']);
  });

  test('each scene requires every supported operation to pass', () {
    expect(scoreCount(10000, ['pass', 'pass']), 'pending');
    expect(scoreCount(100000, ['pass', null]), 'pending');
    expect(scoreCount(100000, ['pass', 'pass']), 'pass');
    expect(scoreCount(100000, ['pass', 'fail']), 'fail');
  });
}
