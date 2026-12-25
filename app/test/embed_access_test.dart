import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/embeds/embeds_list.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'embed_floating_layer_test.dart' as fixture;
import 'support/pump.dart';

Future<void> press(
  WidgetTester tester,
  LogicalKeyboardKey key, [
  LogicalKeyboardKey? modifier,
]) async {
  if (modifier != null) await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  if (modifier != null) await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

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
    await press(tester, LogicalKeyboardKey.tab);
  }
  expect(
    focusInside(finder),
    isTrue,
    reason: '$finder must be reachable by Tab',
  );
}

Future<void> command(WidgetTester tester, String text) async {
  await press(tester, LogicalKeyboardKey.keyK, LogicalKeyboardKey.controlLeft);
  await tester.pump(const Duration(milliseconds: 250));
  await tester.enterText(find.byType(TextField), text);
  await tester.pump();
  await press(tester, LogicalKeyboardKey.enter);
  await tester.pump(const Duration(milliseconds: 250));
}

List<String> announcements(WidgetTester tester) {
  final messages = <String>[];
  const channel = MethodChannel('canvelis/accessibility');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    expect(call.method, 'announce');
    messages.add(call.arguments as String);
    return true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return messages;
}

Finder picture(int id) => find.byKey(ValueKey('floating-embed-$id'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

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
    for (final label in [
      'Go to whiteboard.jpg',
      'Float on screen',
      'Close whiteboard.jpg',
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
      await press(tester, LogicalKeyboardKey.escape);
      expect(core.selectionCount(), 0);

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
      for (final label in [
        'Clone (Ctrl+D)',
        'Layer: move up or down',
        'Minimize',
        'Close (stays in Embeds)',
      ]) {
        expect(find.byTooltip(label), findsOneWidget);
      }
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
      final layer = find.byTooltip('Layer: move up or down');
      await tabTo(tester, layer);
      await press(tester, LogicalKeyboardKey.enter);
      expect(focusInside(find.byTooltip('Move to top')), isTrue);
      await press(tester, LogicalKeyboardKey.enter);
      expect(core.listEmbeds().first.id, copy);
      await press(tester, LogicalKeyboardKey.escape);
      expect(focusInside(layer), isTrue);
      await tabTo(tester, find.byTooltip('Minimize'));
      await press(tester, LogicalKeyboardKey.enter);
      expect(picture(copy), findsNothing);
      expect(spoken, contains('$name minimized.'));
      await tabTo(tester, find.byTooltip('Restore $name'));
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
      await tabTo(tester, find.byTooltip('Close (stays in Embeds)'));
      await press(tester, LogicalKeyboardKey.enter);
      expect(core.listEmbeds().single.state, core.FloatingState.closed);
      expect(spoken, contains('$name closed.'));
      await command(tester, 'Embeds');
      await tabTo(tester, find.byTooltip('Open $name'));
      await press(tester, LogicalKeyboardKey.enter);
      expect(picture(id), findsOneWidget);
      expect(spoken, contains('$name opened.'));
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
