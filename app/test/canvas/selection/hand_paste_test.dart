import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/floating_embeds.dart' show onLinux, openCanvas;
import '../../support/pump.dart';
import '../../support/selection.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
    testWidgets('Hand offers Paste only for a stationary $kind tip', (tester) => onLinux(() async {
      const clipboard = MethodChannel('canvelis/clipboard');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(clipboard, (_) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(clipboard, null));
      await openCanvas(tester);
      await drawAndSelect(tester, const Offset(600, 450), const Offset(800, 450));
      expect(core.selectionCount(), 1);
      await tester.tap(find.byTooltip('Cut (Ctrl+X)'));
      await tester.pump();
      expect(core.selectionCount(), 0);
      expect(core.canPaste(), isTrue);
      await tapDockTool(tester, 'Hand');
      await tester.pump();
      const at = Offset(1000, 200);
      const wait = Duration(milliseconds: 600);
      final drag = await tester.startGesture(at, kind: kind);
      await drag.moveBy(const Offset(20, 0));
      await tester.pump(wait);
      await drag.up();
      expect(find.text('Paste'), findsNothing);
      final cancelled = await tester.startGesture(at, kind: kind);
      await cancelled.cancel();
      await tester.pump(wait);
      expect(find.text('Paste'), findsNothing);
      final still = await tester.startGesture(at, kind: kind);
      await tester.pump(wait);
      await tester.pump();
      expect(find.text('Paste'), findsOneWidget);
      await still.up();
      await tester.tap(find.text('Paste'));
      await tester.pumpAndSettle();
      expect(core.selectionCount(), 1);
      await tester.pumpWidget(const SizedBox.shrink());
    }));
  }
}
