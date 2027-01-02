import 'dart:io';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas_screen/canvas_screen.dart';
import 'package:canvelis/embeds/map_topic.dart';
import 'package:canvelis/embeds/native_map_preview.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/panel.dart';
import 'package:canvelis/extensions/runtime/runtime.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart' show loadTextFonts;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('Study Tools previews and applies full-size Journey at ${width.toInt()} px', (tester) async {
      core.newCanvas();
      final size = Size(width, 720);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
      final host = ExtensionHost(runtime: platformExtensionRuntime()!, store: MemoryExtensionStore());
      addTearDown(host.dispose);
      await tester.runAsync(() async {
        final package = await host.add('${Directory.current.parent.path}/examples/study-tools');
        host.decidePermissions(package, package.undecided, allow: true);
        await host.enable(package);
      });
      final package = host.packages.single;
      expect(package.phase, ExtensionPhase.on, reason: package.problem);
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: CanvasScreen(
        inkLayer: false, canvasIdHex: 'aa', extensions: host,
        settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
      )));
      await settle(tester);
      expect(core.zoomGauge().currentLog10, closeTo(0, 0.001));
      await tester.tap(find.byKey(const ValueKey('dock-more-options')));
      await settle(tester);
      final panel = find.text('Study Tools');
      await tester.ensureVisible(panel);
      await settle(tester);
      await tester.tap(panel);
      await settle(tester);
      final covered = tester.getRect(find.byType(ExtensionPanelCard));
      await tester.tap(find.text('Create Journey map').hitTestable());
      final preview = find.byType(NativeMapPreview);
      await pumpUntil(tester, () => preview.evaluate().isNotEmpty || !package.busy, waitingFor: 'Journey preview');
      await settle(tester);
      expect(preview, findsOneWidget, reason: package.problem);
      final proposal = tester.widget<NativeMapPreview>(preview).preview;
      final topics = [for (final topic in proposal.topics) (topic.heading, topic.rect)];
      expect(topics.map((t) => t.$1), unorderedEquals(['Journey', 'Travel', 'Tickets', 'Route', 'Stay', 'Hotel', 'Meals']));
      final (left, top, w, h) = proposal.landing!.rect;
      if (width == 375) expect(w, greaterThan(width));
      expect(core.listEmbeds(), isEmpty);
      expect(core.canUndo(), isFalse);

      await tester.tap(find.text('Apply').hitTestable());
      await pumpUntil(tester, () => !package.busy, waitingFor: 'Journey approval');
      await settle(tester);
      expect(preview, findsNothing);
      final id = core.listEmbeds().single.id;

      void checkJourney() {
        expect(core.listEmbeds().single.id, id);
        expect(core.zoomGauge().currentLog10, closeTo(0, 0.001));
        final frame = RustEngine().frame(size.width, size.height, 0);
        final revision = frame.assistantRevision!;
        final map = core.mindMap(id: id, revision: revision)!;
        expect(map.layout, core.MapLayout.twoSided);
        expect([for (final topic in map.topics) (topic.heading, topic.rect)], topics);
        expect((w, h), (map.bounds.$3, map.bounds.$4));
        final card = frame.pinned.singleWhere((embed) => embed.id == id);
        expect((card.pictureRect.topLeft - Offset(left, top)).distance, lessThan(0.01));
        expect((card.pictureRect.bottomRight - Offset(left + w, top + h)).distance, lessThan(0.01));
        final root = MapTopic(card, map, map.topics.singleWhere((topic) => topic.id == map.root));
        expect(root.topic.heading, 'Journey');
        expect(root.scale, closeTo(1, 0.001));
        expect((Offset.zero & size).contains(root.screen.center), isTrue);
        expect(covered.contains(root.screen.center), isFalse);
        expect(core.mindMapHit(revision: revision, x: root.screen.center.dx, y: root.screen.center.dy), (id, map.root));
      }

      checkJourney();
      core.undo();
      expect(core.listEmbeds(), isEmpty);
      expect(core.canUndo(), isFalse);
      core.redo();
      expect(core.canRedo(), isFalse);
      checkJourney();
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }
}
