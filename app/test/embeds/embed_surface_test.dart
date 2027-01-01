import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/embeds/embed_surface.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/embeds/web_window.dart' show WebBar;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/map_canvas.dart';
import '../support/memory_store.dart';
import '../support/pills.dart';
import '../support/pump.dart' show coreChanged, settle;
import '../support/text_boxes.dart';

const _size = Size(1280, 800);
const _words = 'Notes for today and the rest of the week';

EmbedSurface _surface(core.EmbedKind kind, List<String> log, {bool finishes = true, bool keeps = true}) => EmbedSurface(
  kind: kind,
  sizing: const ScaledSizing(),
  floats: false,
  editingHoldsPill: true,
  editing: () => null,
  shown: (_) => true,
  title: (embed) => embed.name,
  actions: (_) => const [],
  editor: (_) => null,
  keep: () {
    log.add('keep ${kind.name}');
    return keeps;
  },
  finish: () {
    log.add('finish ${kind.name}');
    return finishes;
  },
  dispose: () => log.add('dispose ${kind.name}'),
);

Future<int> _map(WidgetTester tester, {Autosave? autosave}) async {
  await openCanvas(tester, size: _size, autosave: autosave);
  await addMap(tester, _size);
  return core.listEmbeds().single.id;
}

Future<int> _text(WidgetTester tester, {Autosave? autosave}) async {
  await openCanvas(tester, size: _size, autosave: autosave);
  final id = addText(_words, at: const Offset(420, 300), width: 300);
  coreChanged(tester);
  await frames(tester);
  return id;
}

Future<void> _leave(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await settle(tester);
  expect(tester.takeException(), isNull);
}

String _heading() {
  final map = shownMap(_size);
  return map.topics.singleWhere((topic) => topic.id == map.root).heading;
}

Future<String> _savedText(WidgetTester tester) async => (await tester.runAsync(() async {
  final file = await core.saveDocument(canvasId: List.filled(16, 1));
  return (await core.previewStrokes(bytes: file, maxPoints: 10)).embeds.single.text!.text;
}))!;

core.EmbedFrame _card(int id) =>
    core.frame(width: _size.width, height: _size.height, frameIntervalUs: BigInt.zero).pinned.singleWhere((e) => e.id == id);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);
  setUpAll(loadTextFonts);

  test('a kind has one surface', () {
    final text = _surface(core.EmbedKind.text, []);
    expect(() => EmbedSurfaces([text, text]), throwsArgumentError);
    expect(EmbedSurfaces([text]).of(core.EmbedKind.mindMap), isNull);
  });

  test('a surface that holds the canvas stops the ones after it, and closing reaches them all', () {
    final log = <String>[];
    final surfaces = EmbedSurfaces([
      _surface(core.EmbedKind.mindMap, log, finishes: false, keeps: false),
      _surface(core.EmbedKind.text, log),
    ]);
    expect(surfaces.finish(), isFalse);
    expect(surfaces.keep(), isFalse);
    surfaces.dispose();
    expect(log, ['finish mindMap', 'keep mindMap', 'dispose mindMap', 'dispose text']);
  });

  testWidgets('a map frame scales from both corners and cannot float or minimize', (tester) async {
    final id = await _map(tester);
    await tester.enterText(mapEditor, 'Trip');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await openPill(tester, id);
    expect(pillButton(id, 'Pin to canvas'), findsNothing);
    expect(pillButton(id, 'Float on screen'), findsNothing);
    expect(pillButton(id, 'Show Markdown'), findsNothing);
    expect(find.byType(EmbedCornerMark), findsNothing);
    await tester.tap(gripOf(id));
    await settle(tester);
    await settlePill(tester);
    final marks = tester.widgetList<EmbedCornerMark>(find.byType(EmbedCornerMark));
    expect(marks.map((mark) => mark.proportional), [true, true]);
    final before = _card(id);
    final corner = before.pictureRect.bottomRight;
    await press(tester, corner, to: corner + const Offset(60, 0));
    final after = _card(id);
    expect(after.pictureRect.width, greaterThan(before.pictureRect.width));
    expect(after.pictureRect.size.aspectRatio, closeTo(before.pictureRect.size.aspectRatio, 1e-6));
    expect(after.pageWidth, before.pageWidth);
    await openSettings(tester, id);
    expect(find.text('Ask AI'), findsOneWidget);
    expect(find.text('Convert to page'), findsNothing);
    expect(find.byTooltip('Minimize to Embeds'), findsNothing);
  });

  testWidgets('pressing the grip stores the typed topic and selects the whole map', (tester) async {
    final id = await _map(tester);
    await tester.enterText(mapEditor, 'Trip');
    await settlePill(tester);
    await tester.tap(gripOf(id));
    await settle(tester);
    expect(mapEditor, findsNothing);
    expect(mapTopic, findsNothing);
    expect(_heading(), 'Trip');
    expect(_card(id).selected, isTrue);
  });

  testWidgets('a text frame reflows to its least width and offers every placement', (tester) async {
    final id = await _text(tester);
    await openPill(tester, id);
    expect(pillButton(id, 'Float on screen'), findsOneWidget);
    expect(pillButton(id, 'Show Markdown'), findsOneWidget);
    expect(tester.widgetList<EmbedCornerMark>(find.byType(EmbedCornerMark)).map((mark) => mark.proportional), [false, false]);
    final before = _card(id);
    final corner = before.pictureRect.bottomRight;
    await press(tester, corner, to: corner - const Offset(900, 0));
    final after = _card(id);
    expect(after.pictureRect.width, closeTo(40, 1e-6));
    expect(after.pictureRect.height, greaterThan(before.pictureRect.height));
    expect(after.pageZoom, closeTo(before.pageZoom, 1e-9));
    expect(core.textEmbed(id: id)!.text, _words);
    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(_card(id).pictureRect, before.pictureRect);
    await openSettings(tester, id);
    expect(find.text('Convert to page'), findsOneWidget);
    expect(find.text('Ask AI'), findsNothing);
    expect(find.byTooltip('Minimize to Embeds'), findsOneWidget);
  });

  testWidgets('a floating text box keeps its registered tools and actions', (tester) async {
    final id = await _text(tester);
    await pillAction(tester, id, 'Float on screen');
    await settle(tester);
    expect(core.listEmbeds().single.floating, isNotNull);
    await openPill(tester, id);
    expect(pillButton(id, 'Show Markdown'), findsOneWidget);
    await openSettings(tester, id);
    await tester.tap(find.text('Convert to page'));
    await settle(tester);
    expect(core.listEmbeds().single.kind, core.EmbedKind.page);
    expect(core.typedPage(id: id)!.text, _words);
  });

  testWidgets('a frame without a registration offers no bar of another kind', (tester) async {
    final id = await _text(tester);
    await openPill(tester, id);
    final shown = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds));
    await tester.pumpWidget(MaterialApp(home: Material(child: PinnedEmbeds(
      embeds: shown.embeds, inUse: shown.inUse, presses: shown.presses, openPill: id,
      togglePill: (_) {}, pill: (_, _, tools, _) => tools ?? const Text('no bar'),
      viewport: _size, accepts: (_) => true, controls: (child) => child, onResize: shown.onResize,
      onCorner: (_, _) => false, titleOf: shown.titleOf, onSignal: (_) {}, onTouchpad: (_) {},
    ))));
    expect(find.text('no bar'), findsOneWidget);
    expect(find.byType(WebBar), findsNothing);
  });

  for (final (name, open, editor, saved, kept) in [
    ('a map topic', _map, mapEditor, (int _) => _heading(), (WidgetTester _) async => _heading()),
    ('a text box', _openedText, field, (int id) => core.textEmbed(id: id)!.text, _savedText),
  ]) {
    testWidgets('saving while $name is typed keeps the words and the field', (tester) async {
      final autosave = Autosave(MemoryStore());
      await open(tester, autosave: autosave);
      await tester.enterText(editor, 'Half a word');
      await frames(tester);
      final typing = tester.widget<TextField>(editor).controller!
        ..selection = const TextSelection.collapsed(offset: 4);
      await tester.runAsync(autosave.saveNow);
      await settle(tester);
      expect(await kept(tester), 'Half a word');
      expect(tester.widget<TextField>(editor).controller, same(typing));
      expect(typing.selection, const TextSelection.collapsed(offset: 4));
      expect(tester.widget<TextField>(editor).focusNode!.hasFocus, isTrue);
      await _leave(tester);
    });

    testWidgets('the command bar stores $name and closes its field in one step', (tester) async {
      final id = await open(tester);
      await tester.enterText(editor, 'Kept');
      await frames(tester);
      await key(tester, LogicalKeyboardKey.keyK, control: true);
      await settle(tester);
      expect(editor.evaluate().where((e) => (e.widget as TextField).controller?.text == 'Kept'), isEmpty);
      expect(saved(id), 'Kept');
      await _leave(tester);
    });

    testWidgets('closing and opening the canvas again leaves no field of $name behind', (tester) async {
      final id = await open(tester);
      await _leave(tester);
      await openCanvas(tester, size: _size, blank: false);
      await settle(tester);
      expect(editor, findsNothing);
      expect(core.listEmbeds().single.id, id);
      expect(tester.takeException(), isNull);
      await _leave(tester);
    });
  }
}

Future<int> _openedText(WidgetTester tester, {Autosave? autosave}) async {
  final id = await _text(tester, autosave: autosave);
  await key(tester, LogicalKeyboardKey.keyS);
  await press(tester, _card(id).pictureRect.center, times: 2);
  expect(field, findsOneWidget);
  return id;
}
