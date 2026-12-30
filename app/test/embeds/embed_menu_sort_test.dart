import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart' show command;
import '../support/floating_embeds.dart' as fixture;
import '../support/pump.dart' show coreChanged;
import '../support/text_boxes.dart' show loadTextFonts;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  setUpAll(loadTextFonts);

  testWidgets('sorting Embeds preserves layers, history and saved bytes on a phone', (tester) => fixture.onLinux(() async {
    await fixture.openCanvas(tester, size: const Size(375, 812));
    final back = await fixture.addImage(tester, zoom: 1);
    expect(core.startText(x: 150, y: 380), isTrue);
    final note = core.addStyledText(text: 'Note', color: 0xff112233, size: 20, wrap: 0, width: 100, height: 40)!;
    final front = await fixture.addImage(tester, zoom: 1);
    expect(core.renameEmbed(id: back, name: 'Alpha'), isTrue);
    expect(core.renameEmbed(id: front, name: 'Bravo'), isTrue);
    final beforeRename = core.listEmbeds();
    expect(core.renameEmbed(id: note, name: 'Charlie'), isTrue);
    expect(core.renameEmbed(id: note, name: 'Delta'), isTrue);
    core.undo();
    coreChanged(tester);
    await tester.pump();

    Future<List<int>> save() async => (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
    final layers = core.listEmbeds();
    final history = core.debugSessionStats();
    final bytes = await save();
    expect(layers.map((item) => item.id), [front, note, back]);
    expect(history.redoLen, BigInt.one);

    Finder row(int id) => find.byKey(ValueKey('embed-list-row-$id'));
    List<int> visibleOrder() {
      double top(int id) => tester.getTopLeft(row(id)).dy;
      return [front, note, back]..sort((a, b) => top(a).compareTo(top(b)));
    }

    Future<void> tap(Finder target) async {
      expect(target.hitTestable(), findsOneWidget);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    Future<void> sort(String choice) async {
      await tap(find.text('Sort'));
      await tap(find.text(choice));
      expect(core.listEmbeds(), orderedEquals(layers), reason: choice);
      final after = core.debugSessionStats();
      expect((after.undoLen, after.redoLen), (history.undoLen, history.redoLen), reason: choice);
      expect(await save(), orderedEquals(bytes), reason: choice);
    }

    await command(tester, 'Embeds');
    expect(find.text('Tap one to go to it.'), findsOneWidget);
    expect(visibleOrder(), [front, note, back]);
    await sort('Back to front');
    expect(visibleOrder(), [back, note, front]);
    await sort('Type');
    expect(visibleOrder().indexOf(note), anyOf(0, 2));
    await sort('Front to back');
    expect(visibleOrder(), [front, note, back]);
    await sort('Name A–Z');
    expect(visibleOrder(), [back, front, note]);

    core.undo();
    expect(core.listEmbeds(), orderedEquals(beforeRename));
    core.redo();
    core.redo();
    expect(core.listEmbeds().singleWhere((item) => item.id == note).name, 'Delta');
    core.undo();
    expect(core.listEmbeds(), orderedEquals(layers));

    await tap(find.descendant(of: row(back), matching: find.byTooltip('Float on screen')));
    expect(core.listEmbeds().where((item) => item.floating).single.id, back);
  }));
}
