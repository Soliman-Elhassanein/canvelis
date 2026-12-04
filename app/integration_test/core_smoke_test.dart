import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    loadScene(seed: BigInt.from(42), strokes: 10000);
  });
  testWidgets('Flutter reaches the Rust core', (tester) async {
    await tester.pumpWidget(const SpikeApp());
    await tester.pump();
    expect(find.byType(CanvasScreen), findsOneWidget);
    await tester.tap(find.byTooltip('More'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Prediction'), findsOneWidget);
  });
}
