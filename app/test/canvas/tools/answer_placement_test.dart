import 'dart:async';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/settings.dart' show CanvasSetupDefaults, DeviceSettings;
import 'package:canvelis/screens/answer_actions.dart';
import 'package:canvelis/screens/answer_render.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart' show openCanvas;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  test('render refusal and replacement are inert, accepted pixels undo once', () async {
    void reset() {
      core.newCanvas();
      RustEngine().frame(820, 900, 0);
    }

    reset();
    final image = await renderAnswer(r'$$x^2$$');
    expect(image, isNotNull);
    expect(await AddImages.addRendered(() async => null, () => true), isFalse);
    final delayed = Completer<void>();
    final pending = AddImages.addRendered(() async {
      await delayed.future;
      return image!.bytes;
    }, () => true);
    reset();
    delayed.complete();
    expect(await pending, isFalse);
    expect(core.listEmbeds(), isEmpty);
    expect(await AddImages.addRendered(() async => image!.bytes, () => true), isTrue);
    expect(core.listEmbeds().single.kind, core.EmbedKind.image);
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });

  test('rejected text leaves no draft placement and stale rectangles cannot write', () {
    core.newCanvas();
    final engine = RustEngine();
    final revision = engine.frame(820, 900, 0).assistantRevision!;
    const box = (32.0, 80.0, 320.0, 180.0);
    const content = (text: 'Answer', size: 18.0, wrap: 240.0, color: 0xff000000, background: null);
    expect(engine.addAnswerText(revision, content, (32.0, 80.0, 0.0, 180.0)), isNull);
    expect(core.textPlace(), isNull);
    expect(engine.addAnswerText(revision, content, box), isNotNull);
    expect(engine.addAnswerVisual(revision, '<html>Answer</html>', box), isNull);
    expect(engine.addAnswerPage(revision, 'Answer', box), isNull);
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });

  for (final width in [820.0, 1280.0]) {
    testWidgets('editable answer leaves the grip slot above its first line at $width', (tester) async {
      core.newCanvas();
      await openCanvas(tester, size: Size(width, 812), blank: false);
      final panel = tester.widget<AssistantPanel>(find.byType(AssistantPanel));
      await panel.addAnswer(AnswerTarget.source, 'Answer Panel draft', () => true);
      await tester.pump();
      final frame = core.frame(width: width, height: 812, frameIntervalUs: BigInt.zero);
      expect(frame.pinnedEmbeds.single.rect[1] - panel.layout.floatingArea.top, greaterThanOrEqualTo(47.99));
    });
  }

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('editable answer clears the open assistant and palette on paper at $width', (tester) async {
      core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
      await openCanvas(
        tester,
        size: Size(width, 812),
        blank: false,
        settings: const DeviceSettings(
          penPopupShown: true,
          seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
        ),
      );
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pumpAndSettle();
      final assistant = find.byType(AssistantPanel);
      final panel = tester.widget<AssistantPanel>(assistant);
      final palette = find.byKey(const ValueKey('floating-palette'));
      expect(palette, findsOneWidget);
      await panel.addAnswer(AnswerTarget.source, 'Answer Shell draft', () => true);
      await tester.pumpAndSettle();
      final frame = core.frame(width: width, height: 812, frameIntervalUs: BigInt.zero);
      final rect = frame.pages.single.pinnedEmbeds.single.rect;
      final answer = Rect.fromLTWH(rect[0], rect[1], rect[2], rect[3]);
      final sheet = frame.pages.single.rectScreen;
      final paper = Rect.fromLTRB(sheet[0], sheet[1], sheet[2], sheet[3]).inflate(0.01);
      expect(answer.isEmpty, isFalse);
      expect(paper.contains(answer.topLeft) && paper.contains(answer.bottomRight), isTrue);
      expect(answer.overlaps(tester.getRect(palette)), isFalse);
      expect(answer.overlaps(tester.getRect(find.byKey(const ValueKey('assistant-frame')))), isFalse);
      expect(find.byTooltip('Minimize assistant'), findsOneWidget);
      core.undo();
      expect(core.listEmbeds(), isEmpty);
    });
  }

  testWidgets('page uses the visible paper and a blank Visual is refused', (tester) async {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    core.addPage(afterActive: true);
    await openCanvas(tester, size: const Size(1440, 900), blank: false);
    final panel = tester.widget<AssistantPanel>(find.byType(AssistantPanel));
    await panel.addAnswer(AnswerTarget.visual, '  \r\n ', () => true);
    expect(core.listEmbeds(), isEmpty);
    await panel.addAnswer(AnswerTarget.page, 'Page text', () => true);
    expect(core.listEmbeds().single.kind, core.EmbedKind.page);
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });
}
