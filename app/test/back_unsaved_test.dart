import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/ports.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A store whose writes fail while [failing] is set.
class _Store implements CanvasStore {
  bool failing = true;
  int writes = 0;

  @override
  Future<void> save() async {
    writes++;
    if (failing) throw StateError('write failed');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final dialog = find.text('Unsaved ink');
  final retry = find.widgetWithText(FilledButton, 'Try again');
  final leave = find.widgetWithText(TextButton, 'Leave without saving');

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// A canvas with an unsaved edit whose failure report throws, as a broken notice would.
  Future<(_Store, bool Function())> open(WidgetTester tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final store = _Store();
    final autosave = Autosave(store, onFailure: (_) => throw StateError('the failure report failed'));
    var left = false;
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(inkLayer: false, autosave: autosave, onBack: () => left = true),
    ));
    autosave.edited();
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(dialog, findsOneWidget, reason: 'Back after a failed save asks what to do');
    expect(left, isFalse);
    return (store, () => left);
  }

  /// Closes the screen with a working store, since closing saves too.
  Future<void> close(WidgetTester tester, _Store store) async {
    store.failing = false;
    await tester.pumpWidget(const SizedBox.shrink());
  }

  testWidgets('after a failed save, Back stays on dismiss and asks again', (tester) async {
    final (store, left) = await open(tester);
    await tester.tapAt(const Offset(5, 5));
    await settle(tester);
    expect(dialog, findsNothing);
    expect(left(), isFalse);
    expect(find.byType(CanvasScreen), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(dialog, findsOneWidget);
    expect(store.writes, 2);
    await close(tester, store);
  });

  testWidgets('after a failed save, Try again asks again until the save lands, then leaves', (tester) async {
    final (store, left) = await open(tester);
    await tester.tap(retry);
    await settle(tester);
    expect(dialog, findsOneWidget, reason: 'the retry failed too');
    expect((store.writes, left()), (2, false));
    store.failing = false;
    await tester.tap(retry);
    await settle(tester);
    expect(dialog, findsNothing);
    expect((store.writes, left()), (3, true));
    await close(tester, store);
  });

  testWidgets('after a failed save, Leave without saving leaves', (tester) async {
    final (store, left) = await open(tester);
    await tester.tap(leave);
    await settle(tester);
    expect(dialog, findsNothing);
    expect((store.writes, left()), (1, true));
    await close(tester, store);
  });
}
