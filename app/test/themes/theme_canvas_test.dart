import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pictures.dart';
import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('changing the app palette preserves the paper, drawing, text and picture pixels', (tester) async {
    await openCanvas(tester);
    core.setPenStyle(color: 0xff384ac0, widthPx: 8);
    inkLine(460, 270, 790, 275);
    core.setTool(tool: core.Tool.highlight);
    core.setHighlighterStyle(color: 0xffffaf00, widthPx: 20);
    inkLine(460, 310, 790, 310);
    core.addStyledText(text: 'Coastal studies', color: 0xff463361, size: 24, wrap: 0, width: 220, height: 48);
    await tester.runAsync(() async => addImages([await quartersPng(0xff2e5c9a)], (720, 510)));
    core.selectEmbeds(ids: []);
    coreChanged(tester);
    await frames(tester);
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    final embeds = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).pinned;
    final pills = [for (final e in embeds) if (faceOf(e.id).evaluate().isNotEmpty) tester.getRect(faceOf(e.id)).inflate(1)];
    final card = embeds.singleWhere((e) => e.kind == core.EmbedKind.image).card;
    final shadow = card.outerRect.inflate(cardShadowReach);
    bool content(Offset p) => !pills.any((pill) => pill.contains(p)) && (!shadow.contains(p) || card.scaleRadii().deflate(2).contains(p));
    Future<Uint32List> pixels() async {
      final image = await look(tester);
      final data = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
      image.dispose();
      final words = data.buffer.asUint32List();
      return Uint32List.fromList([
        for (var y = 240; y < 560; y++)
          for (var x = 400; x < 880; x++)
            if (content(Offset(x + .5, y + .5))) words[y * 1280 + x],
      ]);
    }

    await settle(tester);
    final before = await pixels();
    expect(before.toSet().length, greaterThan(10));
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.forPalette(const ThemeLibrary(selected: 'Arctic').current, Brightness.dark),
      themeAnimationDuration: Duration.zero,
      builder: app.builder,
      home: app.home,
    ));
    await frames(tester);
    expect(await pixels(), orderedEquals(before));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
