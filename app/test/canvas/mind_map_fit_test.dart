import 'package:canvelis/canvas/render/mind_map.dart';
import 'package:canvelis/export/text_export.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/export.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/export_pages.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    for (final (family, names) in [
      ('InstrumentSans', ['InstrumentSans-Regular', 'InstrumentSans-Bold']),
      ('IBMPlexSansArabic', ['IBMPlexSansArabic-Regular', 'IBMPlexSansArabic-Bold']),
    ]) {
      final loader = FontLoader(family);
      for (final name in names) {
        loader.addFont(rootBundle.load('assets/fonts/$name.ttf'));
      }
      await loader.load();
    }
  });

  BigInt revision() => frame(width: 1200, height: 800, frameIntervalUs: BigInt.zero).assistantRevision!;

  MindMapOut mapWith(List<String> headings) {
    newCanvas();
    final id = addMindMap(revision: revision(), name: 'Map')!;
    final edits = [MapEditIn(kind: MapEditKind.heading, topic: 1, text: headings.first)];
    for (var i = 1; i < headings.length; i++) {
      edits
        ..add(
          MapEditIn(
            kind: MapEditKind.insert,
            parent: i.isOdd ? 1 : i,
            index: i.isOdd ? i ~/ 2 : 0,
            side: BranchSide.right,
          ),
        )
        ..add(MapEditIn(kind: MapEditKind.heading, topic: i + 1, text: headings[i]));
    }
    final turn = beginMindMapEdit(id: id, revision: revision())!;
    expect(editMindMap(turn: turn, edits: edits, images: const []), isNotNull);
    return mindMap(id: id, revision: revision())!;
  }

  test('the measured heading always fits inside the card the core sized for it', () {
    const headings = [
      'Japan trip',
      'Places',
      'Tokyo, with three days in Shinjuku and a day by the bay',
      'رحلة إلى كيوتو والمعابد القديمة في الجبال',
      'WWWWWWWWWW MMMMMMMMMMMMMMMMMMMMMMMMMMMM',
      'Budget\nand\nsavings',
      'Élèves, naïveté & œuvres: 1,234.56 %',
      'Supercalifragilisticexpialidocious-antidisestablishmentarianism',
      'x',
    ];
    for (final rotate in [0, 2, 4, 7]) {
      final map = mapWith([...headings.skip(rotate), ...headings.take(rotate)]);
      expect(map.topics, hasLength(headings.length));
      for (final topic in map.topics) {
        final card = Offset.zero & mapRect(topic.rect).size;
        final text = mapHeadingBox(topic);
        expect(topic.centered, isTrue);
        expect(
          text.top >= 9 && text.bottom <= card.bottom - 9 && text.left >= 12 && text.right <= card.right - 12,
          isTrue,
          reason: '${topic.heading} $text $card',
        );
      }
    }
  });

  testWidgets('an exported heading keeps its size, color and place in the card', (tester) async {
    final map = mapWith(['Japan trip', 'Food']);
    final (_, _, width, height) = map.bounds;
    final geometry = ExportGeometry(
      pages: [
        exportPage(
          width: width,
          height: height,
          embeds: [
            ExportEmbed(
              assetId: 0,
              pageWidth: width,
              left: 0,
              top: 0,
              right: width,
              bottom: height,
              overflow: false,
              damaged: false,
              inkFrom: 0,
              mindMap: map,
            ),
          ],
        ),
      ],
      droppedDeepInk: 0,
      unitPerPx: 1,
      stackWidth: width,
      stackHeight: height,
      images: const [],
    );
    final texts = (await tester.runAsync(() => exportTexts(geometry, outlines: false)))!;
    final drawn = <(Rect, Color, double)>[];
    texts.drawMap(map, Rect.fromLTWH(0, 0, width, height), Rect.fromLTWH(0, 0, width, height), (box, at, _, _, _) {
      if (box.words.isEmpty) return;
      final area = box.words.map((word) => word.place).reduce((a, b) => a.expandToInclude(b)).shift(at);
      drawn.add((area, box.words.first.color, box.words.first.size));
    });
    expect([for (final word in drawn) word.$3], [23, 18]);
    expect([for (final word in drawn) word.$2], [BrandTokens.light.sheetPlain, darkTextColor]);
    for (final (index, topic) in map.topics.indexed) {
      final card = mapRect(topic.rect).shift(-mapRect(map.bounds).topLeft);
      expect((drawn[index].$1.center - card.center).distance, lessThan(1.5));
    }
  });
}
