import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/embeds/embeds_list.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, EmbedListItem;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

EmbedListItem item(int id, String name, EmbedKind kind) => EmbedListItem(
  id: id,
  name: name,
  kind: kind,
  floating: false,
  assetId: 0,
  damaged: false,
  layerIndex: 0,
  layerCount: 1,
);

void main() {
  late EmbedImages images;
  late List<Object> calls;
  setUp(() {
    images = EmbedImages((_) => null);
    calls = [];
  });
  tearDown(() => images.dispose());

  Widget panel(List<EmbedListItem> items, {double scale = 1}) => MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
      child: child!,
    ),
    home: Scaffold(
      body: SingleChildScrollView(
        child: EmbedsList(
          items: items,
          images: images,
          onGoTo: calls.add,
          onSwitch: calls.add,
          onLayer: (id, _) => calls.add(id),
          onState: (id, _) => calls.add(id),
          onDelete: calls.add,
        ),
      ),
    ),
  );

  Finder row(int id) => find.byKey(ValueKey('embed-list-row-$id'));

  void expectOrder(WidgetTester tester, List<int> ids) {
    final tops = ids.map((id) => tester.getTopLeft(row(id)).dy).toList();
    expect(tops, orderedEquals(tops.toList()..sort()));
  }

  Future<void> choose(WidgetTester tester, String label) async {
    await tester.tap(find.text('Sort'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.check), findsOneWidget);
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Sort embeds: $label'), findsOneWidget);
  }

  testWidgets('sort uses display titles and keeps ties in incoming order', (
    tester,
  ) async {
    final items = List<EmbedListItem>.unmodifiable([
      item(4, 'zebra', EmbedKind.web),
      item(3, 'apple', EmbedKind.image),
      item(2, 'Apple', EmbedKind.sound),
      item(1, 'Banana', EmbedKind.image),
    ]);
    await tester.pumpWidget(panel(items));
    expect(find.text('Tap one to go to it.'), findsOneWidget);
    expect(find.byTooltip('Sort embeds: Front to back'), findsOneWidget);
    expectOrder(tester, [4, 3, 2, 1]);
    await choose(tester, 'Back to front');
    expectOrder(tester, [1, 2, 3, 4]);
    await choose(tester, 'Name A–Z');
    expectOrder(tester, [3, 2, 1, 4]);
    await choose(tester, 'Type');
    expectOrder(tester, [2, 3, 1, 4]);
    await choose(tester, 'Front to back');
    expectOrder(tester, [4, 3, 2, 1]);
    expect(calls, isEmpty);
  });

  testWidgets('refresh keeps sort and actions use the current item', (
    tester,
  ) async {
    await tester.pumpWidget(panel([item(1, 'Old', EmbedKind.image)]));
    await choose(tester, 'Name A–Z');
    await tester.pumpWidget(panel([]));
    expect(find.text('Sort'), findsNothing);
    final current = item(1, 'Atlas', EmbedKind.image);
    final items = [item(2, 'Book', EmbedKind.text), current];
    await tester.pumpWidget(panel(items));
    expectOrder(tester, [1, 2]);
    expect(items.last, same(current));
    expect(calls, isEmpty);
    await tester.tap(find.text('Atlas'));
    await tester.tap(find.descendant(
      of: row(1),
      matching: find.byTooltip('Float on screen'),
    ));
    await tester.tap(find.byTooltip('Layer of Atlas'));
    await tester.tap(find.byTooltip('Delete Atlas'));
    expect(calls, [same(current), same(current), 1, 1]);
  });

  testWidgets('keyboard opens sort at large phone text size', (tester) async {
    tester.view.physicalSize = const Size(375, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(panel([item(1, 'Map', EmbedKind.image)], scale: 2));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Back to front'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Back to front'), findsNothing);
    expect(calls, isEmpty);
  });
}
