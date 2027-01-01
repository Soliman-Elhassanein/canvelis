import 'dart:async';
import 'dart:io';

import 'package:canvelis/ai/keys.dart';
import 'package:canvelis/canvas/adapters/browser_excerpt.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_clipboard.dart';
import 'package:canvelis/screens/assistant_images.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/screens/canvas_layout.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart';
import '../../support/text_boxes.dart' show frames, key;

class _Layout extends Fake implements CanvasChromeLayout {
  @override
  Rect get floatingArea => const Rect.fromLTWH(0, 0, 375, 600);
  @override
  bool get wide => false;
}

class _Clipboard extends Fake implements EmbedClipboard {
  Future<List<ImageInput>?> Function() readImages = () async => null;
  @override
  Future<List<ImageInput>?> readPaste({required bool internal, void Function(String)? onText, bool images = true}) {
    expect(internal, isFalse);
    return readImages();
  }
}

class _StalledImage extends Fake implements File {
  final chunks = StreamController<List<int>>();

  @override
  String get path => 'dropped.png';

  @override
  Future<int> length() async => 100;

  @override
  Stream<List<int>> openRead([int? start, int? end]) => chunks.stream;
}

void main() {
  const path = 'test/fixtures/embeds/intake/corners.png';
  final png = File(path).readAsBytesSync();
  final draft = find.byKey(const ValueKey('assistant-draft'));
  final chips = find.byType(InputChip);
  late _Clipboard clipboard;
  late List<String> notices;
  late AssistantPick picker;

  Future<void> open(WidgetTester tester, {DeviceSettings settings = const DeviceSettings()}) async {
    clipboard = _Clipboard();
    notices = [];
    final panel = GlobalKey<AssistantPanelState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              AssistantPanel(
                key: panel,
                skills: null,
                settings: settings,
                openSettings: () {},
                revision: BigInt.one,
                pin: null,
                addAnswer: (_, _, _) async {},
                changePin: (_, _, _, _) => false,
                clipboard: clipboard,
                acceptsDrops: false,
                pick: (request) {
                  picker = request;
                  return true;
                },
                cancelPick: () {},
                notice: notices.add,
                layout: _Layout(),
                hidden: false,
                focusCanvas: () => FocusManager.instance.primaryFocus?.unfocus(),
              ),
            ],
          ),
        ),
      ),
    );
    panel.currentState!.toggle();
    await tester.pump();
    await tester.enterText(draft, 'Study');
  }

  testWidgets('unsupported selection gives manual paste guidance without reading the clipboard', (tester) async {
    await open(tester);
    clipboard.readImages = () => fail('Unexpected clipboard read');
    await tester.state<AssistantPanelState>(find.byType(AssistantPanel)).reviewBrowser(null);
    expect(notices.single, contains('paste'));
    expect(tester.widget<TextField>(draft).controller!.text, 'Study');
    expect(chips, findsNothing);
  });

  for (final width in [375, 820, 1440]) {
    testWidgets('browser review restores the draft and removes the excerpt at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width.toDouble(), 800);
      addTearDown(tester.view.reset);
      await open(tester);
      final state = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
      state.toggle();
      await tester.pump();
      const words = '  مثال 🌍\nexact  ';
      var releases = 0;
      Future<void> review(String action, {bool stale = false}) async {
        var current = true;
        final result = state.reviewBrowser(BrowserExcerpt(words, () => current, () => releases++));
        await tester.pumpAndSettle();
        expect(find.text(words), findsOneWidget);
        expect(find.text('Browser excerpt 1'), findsOneWidget);
        current = !stale;
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
        await result;
      }
      await review('Cancel');
      expect(releases, 1);
      expect(draft, findsNothing);
      await review('Add', stale: true);
      expect(releases, 2);
      expect(chips, findsNothing);
      expect(notices.removeLast(), contains('verify'));
      await review('Add');
      expect(tester.widget<TextField>(draft).controller!.text, 'Study');
      expect(chips, findsOneWidget);
      expect(await state.validatePdf(() => true), isFalse);
      await tester.tap(find.byTooltip('Send'));
      await frames(tester);
      expect(notices.single, contains('Remove references'));
      expect(releases, 2);
      await tester.tap(find.byTooltip('Remove Browser excerpt 1'));
      await tester.pump();
      expect(releases, 3);
      expect(chips, findsNothing);
      expect(tester.widget<TextField>(draft).controller!.text, 'Study');
    });
  }

  testWidgets('minimize completes a drop stalled after resolving its file', (tester) async {
    await open(tester);
    final file = _StalledImage();
    var streamDone = false;
    unawaited(file.chunks.done.then<void>((_) => streamDone = true));
    final state = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
    var done = false;
    unawaited(IOOverrides.runZoned(
      () => state.dropImages(Offset.zero, () async => [ImagePath(file.path)]),
      createFile: (_) => file,
      fseGetType: (_, _) async => FileSystemEntityType.file,
    ).then<void>((_) => done = true));
    await tester.pump();
    expect(file.chunks.hasListener, isTrue);
    expect(done, isFalse);
    await tester.tap(find.byTooltip('Minimize assistant'));
    await tester.pump();
    expect(done, isTrue);
    expect(file.chunks.hasListener, isFalse);
    expect(streamDone, isTrue);
    await file.chunks.close();
    expect(file.chunks.isClosed, isTrue);
    state.toggle();
    await tester.pump();
    var released = false;
    unawaited(state.dropImages(Offset.zero, () async => [ImageBytes(png)]).then<void>((_) => released = true));
    await tester.pump();
    expect(released, isFalse);
    state.toggle();
    await tester.pump();
    expect(released, isTrue);
    state.toggle();
    await tester.pump();
    expect(chips, findsNothing);
    expect(notices, isEmpty);
  });

  for (final image in [false, true]) {
    testWidgets('draft edit and undo invalidate a delayed ${image ? "image" : "text"} paste', (tester) async {
      await open(tester);
      final controller = tester.widget<TextField>(draft).controller!;
      controller.selection = const TextSelection(baseOffset: 0, extentOffset: 5);
      final before = controller.value;
      final pending = Completer<List<ImageInput>>();
      var started = false;
      clipboard.readImages = () {
        started = true;
        return pending.future;
      };
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData' ? {'text': 'Late'} : null,
      );
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      expect(started, isTrue);
      controller.text = 'Changed';
      controller.value = before;
      pending.complete(image ? [ImageBytes(png)] : []);
      await tester.pump();
      clipboard.readImages = () async => [ImageBytes(png)];
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      await pumpUntil(tester, () => chips.evaluate().length == 1);
      expect(controller.value, before);
      expect(notices, isEmpty);
    });
  }

  test('count, stored dimensions and aggregate decoded bytes are checked together', () {
    expect(assistantImageLimit(List.filled(19, png), png), isNull);
    expect(assistantImageLimit(List.filled(20, png), png), isNotNull);
    final large = Uint8List.fromList(png);
    ByteData.sublistView(large)
      ..setUint32(16, 4096)
      ..setUint32(20, 4096);
    expect(assistantImageLimit([], large), isNull);
    expect(assistantImageLimit([large], large), isNotNull);
    ByteData.sublistView(large).setUint32(16, 4097);
    expect(assistantImageLimit([], large), isNotNull);
  });

  testWidgets('four focused pastes retain three after removal and native text paste still replaces selection', (
    tester,
  ) async {
    await open(tester);
    clipboard.readImages = () async => [ImageBytes(png)];
    for (var n = 1; n <= 4; n++) {
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      await pumpUntil(tester, () => chips.evaluate().length == n);
    }
    expect(notices, isEmpty);
    expect(find.byTooltip('Remove Image 4').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('Remove Image 4'));
    await tester.pumpAndSettle();
    expect(chips, findsNWidgets(3));
    await tester.tap(draft);
    await tester.pump();
    final controller = tester.widget<TextField>(draft).controller!;
    controller.selection = const TextSelection(baseOffset: 0, extentOffset: 5);
    clipboard.readImages = () async => [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData' ? {'text': 'Notes'} : null,
    );
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(controller.text, 'Notes');
    await tester.tap(find.byTooltip('Inspect context'));
    await tester.pumpAndSettle();
    expect(find.text('Context (3)'), findsOneWidget);
    expect(find.text('Image 4'), findsNothing);
  });

  testWidgets('toolbar paste works without text and a blur invalidates a pending paste', (tester) async {
    await open(tester);
    clipboard.readImages = () async => [ImageBytes(png)];
    await tester.longPress(draft);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste'));
    await pumpUntil(tester, () => chips.evaluate().length == 1);
    final pending = Completer<List<ImageInput>>();
    clipboard.readImages = () => pending.future;
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    FocusManager.instance.primaryFocus!.unfocus();
    await tester.pump();
    await tester.tap(draft);
    await tester.pump();
    pending.complete([ImageBytes(png)]);
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
    expect(chips, findsOneWidget);
  });

  testWidgets('crop while file chooser is open shares the final image slot', (tester) async {
    await open(tester);
    final files = Completer<List<String>>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/file_selector'),
      (_) => files.future,
    );
    await tester.tap(find.byTooltip('Attach images'));
    await tester.pump();
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    for (var i = 0; i < AddImages.maxImages; i++) {
      picker.crop(png);
    }
    files.complete([path]);
    await tester.pumpAndSettle();
    expect(notices, [imageLimitMessage]);
    expect(chips, findsNWidgets(AddImages.maxImages));
    expect(find.text('Image 1'), findsNothing);
  });

  testWidgets('minimize revokes an unfinished paste and unsupported data gives feedback', (tester) async {
    await open(tester);
    final pending = Completer<List<ImageInput>>();
    clipboard.readImages = () => pending.future;
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    await tester.tap(find.byTooltip('Minimize assistant'));
    await tester.pump();
    tester.state<AssistantPanelState>(find.byType(AssistantPanel)).toggle();
    pending.complete([ImageBytes(png)]);
    await tester.pumpAndSettle();
    await tester.tap(draft);
    clipboard.readImages = () async => [ImageBytes(Uint8List(20))];
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    await pumpUntil(tester, () => notices.isNotEmpty);
    expect(chips, findsNothing);
    expect(notices.single, contains('PNG'));
  });

  testWidgets('a stale PDF excerpt blocks credential lookup after picking ends', (tester) async {
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        reads++;
        return null;
      },
    );
    await open(tester);
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    var fresh = true;
    picker.pdfText!('reading.pdf · p. 1 · text', 'Selected', () async => fresh);
    await pumpUntilFound(tester, chips);
    picker.done();
    await tester.pump();
    fresh = false;
    await tester.tap(find.byTooltip('Send'));
    await frames(tester);
    expect(reads, 0);
    expect(notices.single, contains('Remove or reselect the linked PDF text'));
    expect(tester.widget<TextField>(draft).controller!.text, 'Study');
    expect(chips, findsOneWidget);
  });

  for (final action in ['Stop', 'Edit', 'Remove', 'Continue']) {
    testWidgets('a pending PDF text check respects $action before key lookup', (tester) async {
      var reads = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async {
          reads++;
          return null;
        },
      );
      await open(tester);
      await tester.tap(find.byTooltip('Pick from canvas'));
      await tester.pump();
      final pending = Completer<bool>();
      var checks = 0;
      const label = 'reading.pdf · p. 1 · text';
      picker.pdfText!(label, 'Reviewed', () => ++checks == 1 ? Future.value(true) : pending.future);
      await pumpUntilFound(tester, chips);
      picker.done();
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await tester.pump();
      expect(checks, 2);
      expect(reads, 0);
      expect(find.byTooltip('Stop'), findsOneWidget);
      switch (action) {
        case 'Stop':
          await tester.tap(find.byTooltip('Stop'));
        case 'Edit':
          await tester.enterText(draft, 'Study more');
        case 'Remove':
          await tester.tap(find.byTooltip('Remove $label'));
      }
      pending.complete(true);
      await frames(tester);
      expect(reads, action == 'Continue' ? 1 : 0);
      expect(chips, action == 'Remove' ? findsNothing : findsOneWidget);
      expect(find.byTooltip('Stop'), findsNothing);
      expect(find.byTooltip('Retry'), action == 'Continue' ? findsOneWidget : findsNothing);
      expect(tester.widget<TextField>(draft).controller!.text, action == 'Edit' ? 'Study more' : 'Study');
    });
  }

  testWidgets('a reviewed fraction excerpt is sent exactly as reviewed', (tester) async {
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        reads++;
        return null;
      },
    );
    await open(tester);
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    picker.pdfText!('reading.pdf · p. 1 · text', 'risk 3/4 in adults', () async => true);
    await pumpUntilFound(tester, chips);
    picker.done();
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    await frames(tester);
    expect(reads, 1);
    expect(chips, findsOneWidget);
    expect(find.byTooltip('Retry'), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'Study');
  });

  testWidgets('an excerpt containing a local path is declined when it is added', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    picker.pdfText!('reading.pdf · p. 1 · text', 'See /home/me/private.pdf now', () async => true);
    await frames(tester);
    expect(notices.single, contains('file path'));
    expect(chips, findsNothing);
  });

  testWidgets('an excerpt with an ordinary fraction is added exactly as reviewed', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    picker.pdfText!('reading.pdf · p. 1 · text', 'risk 3/4 in adults', () async => true);
    await pumpUntilFound(tester, chips);
    expect(notices, isEmpty);
    expect(chips, findsOneWidget);
  });

  testWidgets('a crop too large for the endpoint is declined before Send', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    final large = Uint8List.fromList(png);
    ByteData.sublistView(large)
      ..setUint32(16, 4096)
      ..setUint32(20, 4096);
    picker.crop(large);
    await tester.pump();
    expect(chips, findsNothing);
    expect(notices.single, contains('reference limit'));
  });

  testWidgets('a snapshot reaches credential lookup and ignores late Add', (tester) async {
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        reads++;
        return null;
      },
    );
    await open(tester);
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    const label = 'reading.pdf · p. 1 · snapshot';
    picker.pdfCrop!(label, png);
    picker.done();
    await tester.pump();
    picker.pdfCrop!(label, png);
    await tester.tap(find.byTooltip('Send'));
    await frames(tester);
    expect(chips, findsOneWidget);
    expect(reads, 1);
    expect(find.byTooltip('Retry'), findsOneWidget);
  });

  testWidgets('PDF crops share the image budget with canvas crops', (tester) async {
    await open(tester);
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    for (var i = 0; i < AddImages.maxImages; i++) {
      picker.crop(png);
    }
    picker.pdfCrop!('reading.pdf · p. 1 · snapshot', png);
    await frames(tester);
    expect(notices, [imageLimitMessage]);
    expect(chips, findsNWidgets(AddImages.maxImages));
    expect(find.textContaining('reading.pdf'), findsNothing);
  });

  for (final supported in [false, true]) {
    testWidgets('pasted image keeps its draft on failed send, supported model $supported', (tester) async {
      var reads = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async {
          reads++;
          return null;
        },
      );
      await open(tester, settings: supported ? const DeviceSettings() : const DeviceSettings(aiModel: 'unknown'));
      clipboard.readImages = () async => [ImageBytes(png)];
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      await pumpUntilFound(tester, chips);
      await tester.tap(find.byTooltip('Send'));
      await pumpUntilFound(tester, find.byTooltip('Retry'));
      expect(reads, supported ? 1 : 0);
      expect(find.textContaining(supported ? 'Check your key' : 'For references'), findsOneWidget);
      expect(tester.widget<TextField>(draft).controller!.text, 'Study');
      expect(chips, findsOneWidget);
    });
  }

  for (final action in ['Stop', 'Edit', 'Minimize assistant', 'Remove Handwriting · Crop 1', 'Change key']) {
    testWidgets('cancel a pending handwriting send on $action', (tester) async {
      final pending = Completer<String?>();
      var reads = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async {
          if (call.method != 'read') return null;
          reads++;
          return pending.future;
        },
      );
      await open(tester);
      await tester.tap(find.byTooltip('Pick from canvas'));
      await tester.pump();
      picker.crop(png);
      picker.done();
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await pumpUntil(tester, () => reads == 1);
      await tester.pump();
      expect(find.byTooltip('Stop'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      if (action == 'Edit') {
        await tester.enterText(draft, 'Changed');
        await tester.enterText(draft, 'Study');
      } else if (action == 'Change key') {
        await AiKeys().save(const DeviceSettings().aiService, null);
      } else {
        await tester.tap(find.byTooltip(action));
      }
      await tester.pump();
      if (action == 'Minimize assistant') {
        tester.state<AssistantPanelState>(find.byType(AssistantPanel)).toggle();
        await tester.pump();
      }
      expect(find.byTooltip('Stop'), findsNothing);
      pending.complete(null);
      await frames(tester);
      expect(find.byTooltip('Retry'), findsNothing);
      expect(tester.widget<TextField>(draft).controller!.text, 'Study');
      expect(chips, action.startsWith('Remove') || action == 'Change key' ? findsNothing : findsOneWidget);
    });
  }

  for (final importFirst in [true, false]) {
    testWidgets('paste and pending credentials exclude one another, import first $importFirst', (tester) async {
      final lookup = Completer<String?>();
      var reads = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async {
          reads++;
          return lookup.future;
        },
      );
      await open(tester);
      final paste = Completer<List<ImageInput>?>();
      var started = false;
      clipboard.readImages = () {
        started = true;
        return paste.future;
      };
      await tester.pump();
      Future<void> send() async {
        await tester.tap(find.byTooltip('Send'));
        await tester.pump();
      }

      if (!importFirst) {
        await send();
        expect(reads, 1);
        expect(find.byTooltip('Stop'), findsOneWidget);
      }
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      expect(started, isTrue);
      if (importFirst) {
        await send();
        expect(reads, 0);
      }
      paste.complete(null);
      await frames(tester);
      expect(find.byTooltip('Stop'), findsNothing);
      lookup.complete(null);
      await frames(tester);
      expect(find.byTooltip('Retry'), findsNothing);
      expect(tester.widget<TextField>(draft).controller!.text, 'Study');
      expect(chips, findsNothing);
    });
  }
}
