import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive
    ..shouldPropagateDevicePointerEvents = true;
  const seconds = int.fromEnvironment('SECONDS', defaultValue: 60);
  const prediction = bool.fromEnvironment('PREDICTION');
  const inkLayer = bool.fromEnvironment('INK_LAYER');

  testWidgets('manual real-device drawing run', (tester) async {
    expect(seconds, greaterThanOrEqualTo(0));
    await RustLib.init();
    core.loadScene(seed: BigInt.from(42), strokes: 10000);
    final records = RunRecords();
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(records: records, inkLayer: inkLayer)));
    await tester.pump();

    Future<void> enableSwitch(int index) async {
      final toggle = find.byType(Switch).at(index);
      await tester.tap(toggle);
      do {
        await tester.pump(const Duration(milliseconds: 16));
      } while (!tester.widget<Switch>(toggle).value);
    }

    if (prediction) {
      await tester.tap(find.byTooltip('More'));
      await tester.pump(const Duration(milliseconds: 200));
      await enableSwitch(0);
      await tester.tap(find.byTooltip('Close'));
      await tester.pump(const Duration(milliseconds: 250));
    }
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(seconds: seconds));
      await records.export();
    });
    binding.reportData = {'runs': {'manual': records.jsonLines()}};
    await tester.pumpWidget(const SizedBox.shrink());
  }, timeout: const Timeout(Duration(seconds: seconds + 30)));
}
