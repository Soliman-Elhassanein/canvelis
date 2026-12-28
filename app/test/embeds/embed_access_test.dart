import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/embeds/embeds_list.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart';
import '../support/floating_embeds.dart' as fixture;
import '../support/pills.dart';
import '../support/pump.dart';

bool focusInside(Finder finder) {
  final target = finder.evaluate().single;
  final focused = FocusManager.instance.primaryFocus?.context;
  if (focused == target) return true;
  var inside = false;
  focused?.visitAncestorElements((ancestor) => !(inside = ancestor == target));
  return inside;
}

Future<void> tabTo(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 80 && !focusInside(finder); i++) {
    await press(tester, find.byType(MenuItemButton).evaluate().isEmpty ? LogicalKeyboardKey.tab : LogicalKeyboardKey.arrowDown);
  }
  expect(
    focusInside(finder),
    isTrue,
    reason: '$finder must be reachable by Tab',
  );
}

Finder picture(int id) => find.byKey(ValueKey('floating-embed-$id'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('keyboard reaches the pinned pill, pin, settings and menu actions', (tester) => fixture.onLinux(() async {
    await fixture.openCanvas(tester);
    final id = await fixture.addImage(tester, zoom: 5);
    final name = core.listEmbeds().single.name;
    expect(find.bySemanticsLabel('Show actions for $name'), findsOneWidget);
    await tabTo(tester, pillOf(id));
    await press(tester, LogicalKeyboardKey.enter);
    await settlePill(tester);
    expect(find.bySemanticsLabel('Hide actions for $name'), findsOneWidget);
    await tabTo(tester, pillButton(id, 'Float on screen'));
    await tabTo(tester, pillButton(id, 'More'));
    await press(tester, LogicalKeyboardKey.enter);
    await settlePill(tester);
    expect(find.bySemanticsLabel('Clone $name'), findsOneWidget);
    expect(find.text('Rename'), findsNothing);
    await tabTo(tester, find.widgetWithText(MenuItemButton, 'Layer'));
  }));

  testWidgets('list reads page and floating state and labels every control', (
    tester,
  ) async {
    final images = EmbedImages((_) => null);
    addTearDown(images.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EmbedsList(
            items: const [
              core.EmbedListItem(
                id: 1,
                name: 'whiteboard.jpg',
                floating: false,
                pageIndex: 1,
                assetId: 1,
                kind: core.EmbedKind.image, damaged: true,
                layerIndex: 0,
                layerCount: 1,
              ),
              core.EmbedListItem(
                id: 2,
                name: 'whiteboard.jpg',
                floating: true,
                state: core.FloatingState.open,
                assetId: 2,
                kind: core.EmbedKind.image, damaged: true,
                layerIndex: 0,
                layerCount: 1,
              ),
              core.EmbedListItem(
                id: 3,
                name: 'notes.pdf',
                floating: true,
                state: core.FloatingState.minimized,
                assetId: 0,
                kind: core.EmbedKind.pdf,
                damaged: false,
                layerIndex: 0,
                layerCount: 1,
              ),
            ],
            images: images,
            onGoTo: (_) {},
            onState: (_, _) {},
            onSwitch: (_) {},
            onLayer: (_, _) {},
            onDelete: (_) {},
          ),
        ),
      ),
    );
    expect(
      find.bySemanticsLabel('Image, whiteboard.jpg, pinned, page 2'),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('Image, whiteboard.jpg, floating, open'),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel('PDF, notes.pdf, floating, minimized'), findsOneWidget);
    for (final action in ['Hide whiteboard.jpg', 'Show notes.pdf']) {
      expect(tester.getSemantics(find.byTooltip(action)).tooltip, action);
    }
    for (final label in [
      'Go to whiteboard.jpg',
      'Float on screen',
      'Pin to canvas',
      'Layer of whiteboard.jpg',
      'Delete whiteboard.jpg',
    ]) {
      expect(find.byTooltip(label), findsWidgets);
    }
  });

  testWidgets(
    'keyboard goes to a pinned embed, restores the previous view and floats it',
    (tester) => fixture.onLinux(() async {
      final spoken = announcements(tester);
      await fixture.openCanvas(tester);
      final id = await fixture.addImage(tester, zoom: 1);
      final name = core.listEmbeds().single.name;
      core.pan(dx: -800, dy: 0);
      coreChanged(tester);
      await tester.pump();
      await command(tester, 'Embeds');
      final go = find.byTooltip('Go to $name');
      await tabTo(tester, go);
      await press(tester, LogicalKeyboardKey.enter);
      expect(core.selectionCount(), 1);
      expect(core.canViewBack(), isTrue);
      await press(
        tester,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.altLeft,
      );
      expect(core.canViewBack(), isFalse);
      expect(core.selectionCount(), 0);
      await press(tester, LogicalKeyboardKey.escape);
      expect(core.selectionCount(), 0);
      expect(go, findsNothing);

      await command(tester, 'Embeds');
      await tabTo(tester, go);
      await press(tester, LogicalKeyboardKey.enter);
      await command(tester, 'Float on screen');
      expect(picture(id), findsOneWidget);
      expect(spoken, contains(startsWith('$name is floating on screen')));
    }),
  );

  testWidgets(
    'floating focus supports actions, move, resize, layer, clipboard and Escape',
    (tester) => fixture.onLinux(() async {
      final spoken = announcements(tester);
      await fixture.openCanvas(tester);
      final id = await fixture.addImage(tester, zoom: 3);
      expect(core.floatEmbed(id: id), isTrue);
      coreChanged(tester);
      await tester.pump();
      final name = core.listEmbeds().single.name;
      expect(
        find.bySemanticsLabel('Image, $name, floating, open'),
        findsOneWidget,
      );

      await tabTo(tester, picture(id));
      final start = fixture.pictureRect(tester, id);
      await press(tester, LogicalKeyboardKey.arrowRight);
      await press(
        tester,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.shiftLeft,
      );
      await press(tester, LogicalKeyboardKey.bracketRight);
      await press(
        tester,
        LogicalKeyboardKey.bracketRight,
        LogicalKeyboardKey.shiftLeft,
      );
      final moved = fixture.pictureRect(tester, id);
      expect(moved.left, closeTo(start.left + 1, 0.01));
      expect(moved.top, closeTo(start.top + 10, 0.01));
      expect(moved.longestSide, closeTo(start.longestSide + 11, 0.01));
      expect(moved.size.aspectRatio, closeTo(start.size.aspectRatio, 0.001));

      await press(tester, LogicalKeyboardKey.enter);
      final pin = find.byTooltip('Pin to canvas');
      expect(focusInside(pin), isTrue);
      await tabTo(tester, pillButton(id, 'More'));
      await press(tester, LogicalKeyboardKey.enter);
      await settlePill(tester);
      for (final label in ['Clone', 'Layer', 'Cut', 'Copy']) {
        expect(find.text(label), findsOneWidget);
      }
      await press(tester, LogicalKeyboardKey.escape);
      await settlePill(tester);
      await press(tester, LogicalKeyboardKey.escape);
      expect(pin, findsNothing);
      expect(focusInside(picture(id)), isTrue);
      await press(tester, LogicalKeyboardKey.escape);
      expect(focusInside(picture(id)), isFalse);
      expect(fixture.pictureRect(tester, id), moved);

      await tabTo(tester, picture(id));
      await press(
        tester,
        LogicalKeyboardKey.keyD,
        LogicalKeyboardKey.controlLeft,
      );
      final copy = core.listEmbeds().first.id;
      expect(copy, isNot(id));
      await press(
        tester,
        LogicalKeyboardKey.bracketLeft,
        LogicalKeyboardKey.controlLeft,
      );
      expect(core.listEmbeds().last.id, copy);
      expect(spoken, contains('$name moved down: at the bottom.'));

      await press(tester, LogicalKeyboardKey.space);
      final settings = pillButton(copy, 'More');
      await tabTo(tester, settings);
      await press(tester, LogicalKeyboardKey.enter);
      await settlePill(tester);
      final layer = find.widgetWithText(MenuItemButton, 'Layer');
      await tabTo(tester, layer);
      await press(tester, LogicalKeyboardKey.enter);
      await settlePill(tester);
      expect(focusInside(find.byTooltip('Move to top')), isTrue);
      await press(tester, LogicalKeyboardKey.enter);
      expect(core.listEmbeds().first.id, copy);
      await press(tester, LogicalKeyboardKey.escape);
      await tabTo(tester, settings);
      await press(tester, LogicalKeyboardKey.enter);
      await settlePill(tester);
      await tabTo(tester, find.widgetWithText(MenuItemButton, 'Delete'));
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(focusInside(find.byTooltip('Minimize to Embeds')), isTrue);
      await press(tester, LogicalKeyboardKey.enter);
      await settlePill(tester);
      expect(picture(copy), findsNothing);
      expect(spoken, contains('$name minimized.'));
      await command(tester, 'Embeds');
      await tabTo(tester, find.descendant(
        of: find.byKey(ValueKey('embed-list-row-$copy')),
        matching: find.byTooltip('Show $name'),
      ));
      await press(tester, LogicalKeyboardKey.enter);
      expect(focusInside(picture(copy)), isTrue);
      expect(spoken, contains('$name restored.'));

      await press(
        tester,
        LogicalKeyboardKey.keyC,
        LogicalKeyboardKey.controlLeft,
      );
      expect(core.canPaste(), isTrue);
      await press(
        tester,
        LogicalKeyboardKey.keyX,
        LogicalKeyboardKey.controlLeft,
      );
      expect(picture(copy), findsNothing);
      await press(
        tester,
        LogicalKeyboardKey.keyV,
        LogicalKeyboardKey.controlLeft,
      );
      expect(core.listEmbeds().where((item) => !item.floating), hasLength(1));
      await press(tester, LogicalKeyboardKey.delete);
      expect(core.listEmbeds().where((item) => !item.floating), isEmpty);
      expect(spoken, contains('$name deleted.'));

      await tabTo(tester, picture(id));
      await press(tester, LogicalKeyboardKey.enter);
      await press(tester, LogicalKeyboardKey.enter);
      expect(core.listEmbeds().single.floating, isFalse);
      await command(tester, 'Float on screen');
      await press(tester, LogicalKeyboardKey.enter);
      await tabTo(tester, pillButton(id, 'More'));
      await press(tester, LogicalKeyboardKey.enter);
      await settlePill(tester);
      await tabTo(tester, find.widgetWithText(MenuItemButton, 'Copy'));
      await press(tester, LogicalKeyboardKey.enter);
      await settlePill(tester);
      expect(spoken, contains('$name copied.'));
      expect(core.listEmbeds().single.state, core.FloatingState.open);
    }),
  );

  testWidgets(
    'leaving a floating image with Tab releases its editing shortcuts',
    (tester) => fixture.onLinux(() async {
      await fixture.openCanvas(tester);
      final id = await fixture.addImage(tester, zoom: 3);
      expect(core.floatEmbed(id: id), isTrue);
      coreChanged(tester);
      await tester.pump();
      await tabTo(tester, picture(id));
      await tabTo(tester, find.byTooltip('More'));
      final hadClip = core.canPaste();
      await press(tester, LogicalKeyboardKey.delete);
      expect(picture(id), findsOneWidget);
      await press(tester, LogicalKeyboardKey.keyX, LogicalKeyboardKey.controlLeft);
      expect(picture(id), findsOneWidget);
      expect(core.canPaste(), hadClip);
    }),
  );

  testWidgets(
    'repeated clipboard actions update the Android live region each time',
    (tester) => fixture.onLinux(() async {
      await fixture.openCanvas(tester);
      final id = await fixture.addImage(tester, zoom: 3);
      expect(core.floatEmbed(id: id), isTrue);
      coreChanged(tester);
      await tester.pump();
      await tabTo(tester, picture(id));
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final message = find.bySemanticsLabel('${core.listEmbeds().single.name} copied.');
      await press(tester, LogicalKeyboardKey.keyC, LogicalKeyboardKey.controlLeft);
      expect(message, findsOneWidget);
      await press(tester, LogicalKeyboardKey.keyC, LogicalKeyboardKey.controlLeft);
      expect(message, findsNothing);
      await tester.pump();
      expect(message, findsOneWidget);
    }),
  );

  testWidgets(
    'keyboard opens the image picker and its error is announced',
    (tester) => fixture.onLinux(() async {
      final spoken = announcements(tester);
      const picker = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(picker, (call) async {
        expect(call.method, 'openFile');
        expect(call.arguments['multiple'], isTrue);
        throw PlatformException(code: 'failed');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
      await fixture.openCanvas(tester);
      await command(tester, 'Add image');
      final message = find.text("Canvelis couldn't open the image picker.");
      expect(message, findsOneWidget);
      expect(spoken, contains("Canvelis couldn't open the image picker."));
      expect(
        find.ancestor(
          of: message,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && (widget.properties.liveRegion ?? false),
          ),
        ),
        findsWidgets,
      );
    }),
  );
}
