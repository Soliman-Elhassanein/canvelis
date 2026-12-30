import 'package:canvelis/canvas/render/text_boxes.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/floating_embeds.dart' show settings;
import '../support/pills.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart';

void main() {
  setUpAll(RustLib.init);
  setUpAll(loadTextFonts);
  final choices = <(String, int?)>[
    ('White', 0xFFFFFFFF), ('Dark', darkTextColor.toARGB32()), ...DrawingPresets.highlighter.colors, ('None', null),
  ];

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('Text colors and transparent backgrounds at $width', (tester) async {
      await openCanvas(tester, size: Size(width, 800));
      await key(tester, LogicalKeyboardKey.keyT);
      expect(find.byTooltip('Background: None'), findsOneWidget);
      expect(find.byTooltip('Font: Pink'), findsNothing);
      await tester.tap(find.byTooltip('Custom font color'));
      await frames(tester);
      expect(find.byKey(const ValueKey('color-picker')), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await frames(tester);
      await tester.tap(find.byTooltip('Font: Blue'));
      await tester.tap(find.byTooltip('Background: Yellow'));
      await frames(tester);
      await tester.tap(find.byKey(const ValueKey('text-choice-box')));
      await frames(tester);
      await press(tester, Offset(width / 2, 400));
      await type(tester, 'Color');
      await key(tester, LogicalKeyboardKey.escape);
      final id = onlyText(tester).id;
      final saved = core.textEmbed(id: id)!;
      expect(saved.color, 0xff38bdf8);
      expect(saved.background, DrawingPresets.yellow);
      core.undo();
      expect(core.textEmbed(id: id), isNull);
      core.redo();
      expect(core.textEmbed(id: id), saved);
      coreChanged(tester);
      await frames(tester);
      await openPill(tester, id);
      expect(find.byTooltip('Text background'), findsNothing);
      expect(pillButton(id, 'Show Markdown'), findsOneWidget);
    });

    for (final dark in [false, true]) {
      testWidgets('text background rendering and contrast at $width dark=$dark', (tester) async {
        final viewport = Size(width, 800);
        await openCanvas(tester, size: viewport, dark: dark, settings: settings);
        core.setTool(tool: core.Tool.draw);
        for (var i = 0; i < 17; i++) {
          final x = width / 2 - 170 + 20 * i;
          core.pointerDown(id: BigInt.one, x: x, y: 515, tUs: BigInt.zero);
          core.pointerMove(id: BigInt.one, x: x + 72, y: 365, tUs: BigInt.from(10000));
          core.pointerUp(id: BigInt.one, tUs: BigInt.from(20000));
        }
        final at = Offset(width / 2 - 120, 390);
        final original = dark ? lightTextColor : darkTextColor;
        final id = addText('Field notes\nA walk by the river', at: at, width: 240, color: original);
        coreChanged(tester);
        await frames(tester);
        final texts = TextBoxes();
        addTearDown(texts.dispose);
        final name = 'background-$width-${dark ? 'dark' : 'light'}';
        for (final (label, color) in choices) {
          expect(core.setTextBackground(id: id, background: color), isTrue);
          coreChanged(tester);
          await frames(tester);
          await keep(tester, '$name-$label');
          final content = core.textEmbed(id: id)!;
          expect(content.background, color);
          expect(content.color, original.toARGB32());
          final box = onlyText(tester);
          final layout = texts.of(box)!;
          if (color == null) {
            expect(layout.color, original);
            continue;
          }
          final light = [layout.color.computeLuminance(), Color(color).computeLuminance()]..sort();
          expect((light.last + .05) / (light.first + .05), greaterThanOrEqualTo(4.5));
          if (width != 375) continue;
          final plain = await look(tester);
          await tester.runAsync(() async {
            for (final image in [plain, texts.picture([box], viewport, 375, 800)]) {
              final bytes = (await image.toByteData())!;
              final pixel = bytes.getUint32(((at.dy.toInt() + 2) * image.width + at.dx.toInt() + 60) * 4);
              expect(pixel, ((color << 8) & 0xFFFFFFFF) | 255);
              image.dispose();
            }
          });
        }
      });
    }
  }
}
