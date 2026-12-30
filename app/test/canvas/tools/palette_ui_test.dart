import 'dart:async';
import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/web_page.dart';

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/canvas_layout.dart';
import 'package:canvelis/screens/canvas_picker.dart';
import 'package:canvelis/screens/color_picker_panel.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart';

class _Page extends WebPage {
  _Page(super.address, this.capture);

  final Future<Uint8List?> Function() capture;

  @override
  Future<Uint8List?> systemPicture() => capture();
  @override
  void go(String address) {}
  @override
  void back() {}
  @override
  void forward() {}
  @override
  void reload() {}
  @override
  void stop() {}
  @override
  void show(bool visible) {}
  @override
  void rest() {}
  @override
  void wake() {}
}

class _PickPresenter extends FlutterPresenter {
  _PickPresenter({required this.damaged});

  final bool damaged;
  bool ready = false;
  Color? pageColor;
  late VoidCallback pageChanged;

  @override
  bool settled(core.FrameOut frame) => ready;

  @override
  void paintScreen(Canvas canvas, core.FrameOut frame, {required double pixelRatio, required bool deviceAligned, bool selectionChrome = true}) {
    final shown = damaged ? core.FrameOut(
      tiles: frame.tiles, activeMesh: frame.activeMesh, pages: frame.pages, activePageIndex: 0, pageCount: 0, spaceKind: frame.spaceKind,
      pinnedEmbeds: [core.EmbedFrame(id: 1, assetId: 1, name: '', rect: Float64List.fromList([10, 10, 80, 80]),
          kind: core.EmbedKind.image, textStamp: 0, pageWidth: 340, damaged: true, selected: false, fullLength: false, seeThrough: false)],
      floatingEmbeds: [core.FloatingEmbedOut(id: 2, assetId: 2, name: '', textStamp: 0, rect: Float64List.fromList([120, 10, 80, 80]),
          kind: core.EmbedKind.image, pageWidth: 340, damaged: true, state: core.FloatingState.open)],
    ) : frame;
    super.paintScreen(canvas, shown, pixelRatio: pixelRatio, deviceAligned: deviceAligned, selectionChrome: selectionChrome);
    if (pageColor case final color?) canvas.drawColor(color, BlendMode.src);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await (FontLoader('InstrumentSans')..addFont(rootBundle.load('assets/fonts/InstrumentSans-Regular.ttf'))).load();
  });

  late DeviceSettings saved;
  const desktop = Size(1440, 900);
  const phone = Size(375, 740);
  const settings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

  Future<void> open(WidgetTester tester, Size size, DeviceSettings start, {_PickPresenter? presenter, VoidCallback? setup, Future<Uint8List?> Function()? capture}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    saved = start;
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    setup?.call();
    if (capture != null) core.addWeb(name: 'a', address: 'https://a.example/', rect: [500, 250, 450, 400]);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      startPage: (address) => _Page(address, capture!),
      inkLayer: false,
      settings: start,
      presenter: presenter == null ? null : (images) {
        presenter.pageChanged = images.pdfPageChanged;
        return presenter;
      },
      onUpdateSettings: (next) async => saved = next,
    )));
    await tester.pump();
    if (capture != null) {
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
    }
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsOneWidget);
  }

  List<String> row(WidgetTester tester) => [
    for (final (name, _) in tester.widget<DrawingStylePopover>(find.byType(DrawingStylePopover)).presets.colors) name,
  ];

  final hex = find.byKey(const ValueKey('color-picker-hex'));
  String draft(WidgetTester tester) => tester.widget<TextField>(hex).controller!.text;

  Future<void> pick(WidgetTester tester, {String? typed}) async {
    expect(find.byTooltip('Pick from canvas'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('add-color')));
    await tester.pump();
    if (typed != null) await tester.enterText(hex, typed);
    final dropper = find.byTooltip('Pick from canvas');
    await tester.ensureVisible(dropper);
    await tester.pump();
    await tester.tap(dropper);
    await tester.pump();
    expect(hex, findsNothing);
  }

  Future<void> picture(WidgetTester tester) async {
    final image = find.descendant(of: find.byType(CanvasPicker), matching: find.byType(RawImage));
    for (var i = 0; i < 50 && image.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(image, findsOneWidget);
  }

  for (final held in [false, true]) {
    testWidgets('wheel zooms while picking with mouse held: $held', (tester) async {
      await open(tester, held ? phone : const Size(820, 1024), settings);
      await pick(tester);
      await picture(tester);
      const point = Offset(150, 240);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: point);
      await mouse.moveTo(point);
      if (held) await mouse.down(point);
      final before = core.zoomReadout();
      if (held) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendEventToBinding(const PointerScrollEvent(position: point, scrollDelta: Offset(0, -120)));
      if (held) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(core.zoomReadout(), isNot(before));
      await picture(tester);
      expect(find.textContaining('#'), findsOneWidget);
      if (held) await mouse.up();
      await mouse.removePointer();
    });
  }

  testWidgets('an updated PDF frame refreshes the lens and pick but idle frames keep the picture', (tester) async {
    final presenter = _PickPresenter(damaged: false);
    await open(tester, desktop, settings, presenter: presenter);
    await pick(tester);
    await picture(tester);
    const point = Offset(500, 400);
    final mouse = await tester.startGesture(point, kind: PointerDeviceKind.mouse);
    await tester.sendEventToBinding(const PointerScrollEvent(position: point, scrollDelta: Offset(0, -120)));
    await tester.pump();
    await picture(tester);
    final raw = find.descendant(of: find.byType(CanvasPicker), matching: find.byType(RawImage));
    final previous = tester.widget<RawImage>(raw).image;
    await tester.pump(const Duration(milliseconds: 50));
    await picture(tester);
    expect(tester.widget<RawImage>(raw).image, same(previous));
    presenter.pageColor = const Color(0xffabc123);
    presenter.pageChanged();
    await tester.pump();
    await picture(tester);
    expect(find.text('#ABC123'), findsOneWidget);
    await mouse.up();
    await tester.pump();
    await tester.pump();
    expect(draft(tester), '#ABC123');
  });

  for (final immediate in [true, false]) {
    testWidgets('zoom picks the new colour under a stationary pen, immediate release: $immediate', (tester) async {
      await open(tester, desktop, settings);
      core.setPenStyle(color: 0xffab1234, widthPx: 24);
      core.pointerDown(id: BigInt.one, x: 400, y: 300, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 400, y: 500, tUs: BigInt.from(20000));
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(30000));
      await pick(tester);
      await picture(tester);
      final pen = await tester.startGesture(const Offset(500, 400), kind: PointerDeviceKind.stylus);
      await tester.pump();
      expect(find.text('#AB1234'), findsNothing);
      await tester.sendEventToBinding(const PointerScrollEvent(position: Offset(300, 400), scrollDelta: Offset(0, -138.63)));
      if (!immediate) {
        await tester.pump();
        await picture(tester);
        expect(find.text('#AB1234'), findsOneWidget);
      }
      await pen.up();
      if (immediate) {
        await tester.tapAt(const Offset(100, 100));
        for (var i = 0; i < 50 && hex.evaluate().isEmpty; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pump();
        }
      }
      await tester.pump();
      await tester.pump();
      expect(draft(tester), '#AB1234');
    });
  }

  testWidgets('two fingers move the view without picking', (tester) async {
    await open(tester, desktop, settings);
    await pick(tester);
    await picture(tester);
    final before = core.zoomReadout();
    final first = await tester.startGesture(const Offset(300, 400));
    final second = await tester.startGesture(const Offset(500, 400));
    await second.moveTo(const Offset(700, 400));
    await tester.pump();
    await picture(tester);
    await second.up();
    await first.up();
    await tester.pump();
    expect(find.byType(CanvasPicker), findsOneWidget);
    expect(core.zoomReadout(), isNot(before));
  });

  testWidgets('keyboard and trackpad zoom while picking', (tester) async {
    await open(tester, desktop, settings);
    await pick(tester);
    await picture(tester);
    final before = core.zoomReadout();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.equal);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(core.zoomReadout(), isNot(before));
    await picture(tester);
    final zoom = core.zoomReadout();
    final pad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    await pad.panZoomStart(const Offset(300, 400));
    await pad.panZoomUpdate(const Offset(300, 400), pan: const Offset(50, 10), scale: 2);
    await pad.panZoomEnd();
    await tester.pump();
    expect(core.zoomReadout(), isNot(zoom));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(CanvasPicker), findsNothing);
  });

  Future<int> releaseSample(WidgetTester tester) async {
    await tester.pump();
    await picture(tester);
    final gesture = await tester.startGesture(desktop.center(Offset.zero));
    await tester.pump();
    final preview = tester.widget<Text>(find.textContaining('#')).data!;
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(CanvasPicker), findsNothing);
    expect(draft(tester), preview);
    return int.parse('FF${preview.substring(1)}', radix: 16);
  }

  testWidgets('an unsettled frame allows cancellation and sampling', (tester) async {
    final presenter = _PickPresenter(damaged: false);
    await open(tester, desktop, settings, presenter: presenter);
    await pick(tester, typed: '#0192ab');
    final failure = find.text("Canvelis couldn't pick a colour here. Try again.");
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Pick from canvas'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(failure, findsNothing);
    expect(draft(tester), '#0192ab');
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    await releaseSample(tester);
    expect(failure, findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a blank visual at 1/16 zoom leaves the canvas pickable', (tester) async {
    await open(tester, desktop, settings, setup: () {
      core.addVisual(name: 'Blank', code: '', rect: [500, 250, 450, 400]);
      core.zoomAt(x: 720, y: 450, factor: 1 / 16);
    });
    await pick(tester);
    await releaseSample(tester);
  });

  for (final fullLength in [false, true]) {
    testWidgets('a pinned PDF awaiting pages does not block picking at 1/16 zoom (full length: $fullLength)', (tester) async {
      await open(tester, desktop, settings, setup: () {
        final id = core.addPdf(name: 'Outline', original: false, link: 'outline.pdf', pages: [(0, 12)], rect: [300, 150, 540, 500])!;
        expect(core.pinEmbed(id: id, shown: [300, 150, 540, 500]), isTrue);
        if (fullLength) expect(core.setPdfLength(id: id, height: 9000), isTrue);
        core.zoomAt(x: 720, y: 450, factor: 1 / 16);
      });
      await pick(tester);
      await releaseSample(tester);
    });
  }

  for (final mode in ['throws', 'missing', 'pending', 'invalid']) {
    testWidgets('website picture ($mode) leaves the page pickable', (tester) async {
      var requested = false;
      await open(tester, desktop, settings, capture: () async {
        requested = true;
        return switch (mode) {
          'throws' => throw StateError('unavailable'),
          'pending' => Completer<Uint8List?>().future,
          'invalid' => Uint8List(1),
          _ => null,
        };
      });
      await pick(tester);
      expect(requested, isTrue);
      if (mode == 'pending') await tester.pump(const Duration(milliseconds: 1500));
      await releaseSample(tester);
    });
  }

  testWidgets('resize during a drag discards late moves and release', (tester) async {
    await open(tester, desktop, settings);
    await pick(tester, typed: '#0192ab');
    final drag = await tester.startGesture(const Offset(100, 220), kind: PointerDeviceKind.mouse);
    tester.view.physicalSize = const Size(820, 900);
    await tester.pump();
    await drag.moveTo(const Offset(180, 250));
    await drag.up();
    await tester.pump();
    expect(draft(tester), '#0192ab');
  });

  testWidgets('damaged pinned and floating images allow picking once the frame settles', (tester) async {
    final presenter = _PickPresenter(damaged: true);
    await open(tester, desktop, settings, presenter: presenter);
    await pick(tester);
    await tester.pump(const Duration(milliseconds: 100));
    presenter.ready = true;
    await tester.pump(const Duration(milliseconds: 100));
    await releaseSample(tester);
    expect(saved.penColor, settings.penColor);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a sample reaches the hex and Add byte for byte', (tester) async {
    const rgb = 0xFF0281FE;
    final added = <int>[];
    await tester.pumpWidget(MaterialApp(home: Material(child: ColorPickerPanel(
      initial: Colors.black, full: false, onPick: () async => rgb,
      onAdd: (color) => added.add(color.toARGB32()), onCancel: () {},
    ))));
    await tester.tap(find.byTooltip('Pick from canvas'));
    await tester.pump();
    expect(draft(tester), '#0281FE');
    expect(added, isEmpty);
    await tester.tap(find.text('Add'));
    expect(added, [rgb]);
  });

  testWidgets('Escape closes a pick and canvas shortcuts stay inactive', (tester) async {
    await open(tester, desktop, settings);
    await pick(tester, typed: '#2194ba');
    await tester.pump();
    await tester.pump();
    expect(find.byType(CanvasPicker), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(CanvasPicker), findsNothing);
    expect(draft(tester), '#2194ba');
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool, core.Tool.draw);
    expect(saved.penColor, settings.penColor);
    expect(core.canUndo(), isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('losing focus drops the capture and late release without drawing', (tester) async {
    await open(tester, phone, settings);
    await pick(tester);
    await tester.pump();
    expect(find.byType(CanvasPicker), findsOneWidget);
    final press = await tester.startGesture(const Offset(100, 220));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await press.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(CanvasPicker), findsNothing);
    expect(saved.penColor, settings.penColor);
    expect(core.canUndo(), isFalse);
  });

  Future<int> sample(WidgetTester tester) async {
    await pick(tester);
    return releaseSample(tester);
  }

  testWidgets('Cancel discards a sample while Add saves it and selects it', (tester) async {
    await open(tester, desktop, settings);
    final before = row(tester);
    await sample(tester);
    await tester.ensureVisible(find.text('Cancel'));
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(row(tester), before);
    expect(saved.penColor, settings.penColor);
    final color = await sample(tester);
    await tester.ensureVisible(find.text('Add'));
    await tester.tap(find.text('Add'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.penColor, color);
    expect(saved.penPalette!.last, color);
    expect(core.canUndo(), isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a full palette still picks for each tip and highlighter without editing the document', (tester) async {
    final palette = List.generate(12, (i) => 0xff102030 + i);
    for (final kind in [...PenKind.values, null]) {
      final start = settings.copyWith(penKind: kind, penPalette: palette, highlighterPalette: palette);
      await open(tester, desktop, start);
      if (kind == null) {
        for (var i = 0; i < 2; i++) {
          await tester.tap(find.byTooltip('Highlighter'));
          await tester.pump();
        }
      }
      expect(find.byKey(const ValueKey('add-color')), findsOneWidget);
      final color = await sample(tester);
      expect(saved.penColor, start.penColor);
      expect(saved.highlighterColor, start.highlighterColor);
      await tester.ensureVisible(find.text('Use'));
      await tester.tap(find.text('Use'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(saved.penKind, start.penKind);
      expect(saved.penWidth, start.penWidth);
      expect(saved.highlighterWidth, start.highlighterWidth);
      expect(saved.penColor, kind == null ? start.penColor : color);
      expect(saved.highlighterColor, kind == null ? color : start.highlighterColor);
      expect(saved.penPalette, palette);
      expect(saved.highlighterPalette, palette);
      expect(core.canUndo(), isFalse);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a mouse click opens the color picker with shade, hue, and Add in reach', (tester) async {
    for (final size in [desktop, const Size(1005, 544), phone, const Size(820, 1180)]) {
      await open(tester, size, settings);
      Future<void> click(Finder control) async {
        expect(control.hitTestable(), findsOneWidget, reason: '$control at $size');
        final mouse = await tester.startGesture(tester.getCenter(control), kind: PointerDeviceKind.mouse);
        await mouse.up();
        await tester.pumpAndSettle();
      }
      await click(find.byKey(const ValueKey('add-color')));
      final before = draft(tester);
      await click(find.byKey(const ValueKey('color-picker-shade')));
      expect(draft(tester), isNot(before));
      final shade = draft(tester);
      await click(find.byKey(const ValueKey('color-picker-hue')));
      expect(draft(tester), isNot(shade));
      final chosen = int.parse(draft(tester).substring(1), radix: 16) | 0xff000000;
      await click(find.byKey(const ValueKey('color-picker-add')));
      expect(saved.penColor, chosen);
    }
  });

  testWidgets('+ opens the picker; Add puts the color at the end of the row, draws with it and saves it',
    (tester) async {
    for (final size in [phone, desktop]) {
      await open(tester, size, settings);
      expect(find.byKey(const ValueKey('color-picker')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('add-color')));
      await tester.pump();
      expect(find.byKey(const ValueKey('color-picker')), findsOneWidget, reason: '$size');
      expect(tester.takeException(), isNull, reason: 'the picker fits at $size');
      await tester.enterText(find.byKey(const ValueKey('color-picker-hex')), '#3d9ccc');
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('color-picker-add')));
      await tester.tap(find.byKey(const ValueKey('color-picker-add')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('color-picker')), findsNothing);
      expect(row(tester).last, 'Custom #3D9CCC');
      expect(saved.penColor, 0xFF3D9CCC);
      expect(saved.penPalette!.last, 0xFF3D9CCC);

      await tester.pumpWidget(const SizedBox.shrink());
      await open(tester, size, DeviceSettings.fromJson(saved.toJson()));
      expect(row(tester).last, 'Custom #3D9CCC', reason: 'the added color survives a restart');
      expect(saved.penColor, 0xFF3D9CCC);
    }
  });

  testWidgets('Cancel closes the picker without adding', (tester) async {
    await open(tester, desktop, settings);
    final before = row(tester);
    await tester.tap(find.byKey(const ValueKey('add-color')));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    expect(find.byKey(const ValueKey('color-picker')), findsNothing);
    expect(row(tester), before);
  });

  Future<void> dragColor(WidgetTester tester, int from, int to, PointerDeviceKind kind) async {
    final start = tester.getCenter(find.byKey(ValueKey('drag-color-$from')));
    final end = tester.getCenter(find.byKey(ValueKey('drag-color-$to')));
    final gesture = await tester.startGesture(start, kind: kind);
    if (kind == PointerDeviceKind.touch) await tester.pump(const Duration(milliseconds: 350));
    for (var i = 1; i <= 8; i++) {
      await gesture.moveTo(Offset.lerp(start, end, i / 8)!);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('dragging a color swaps it with a mouse at once and on touch after a hold; the pen color stays',
    (tester) async {
    await open(tester, desktop, settings);
    expect(row(tester).take(3), ['Dark ink', 'Blue', 'Red']);
    await dragColor(tester, 0, 2, PointerDeviceKind.mouse);
    expect(row(tester).take(3), ['Red', 'Blue', 'Dark ink']);
    expect(saved.penColor, DrawingPresets.darkInk, reason: 'swapping a color does not change the pen color');

    await dragColor(tester, 2, 0, PointerDeviceKind.touch);
    expect(row(tester).take(3), ['Dark ink', 'Blue', 'Red']);

    final quick = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('drag-color-1'))),
      kind: PointerDeviceKind.touch);
    await quick.moveBy(const Offset(120, 0));
    await quick.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(row(tester).take(3), ['Dark ink', 'Blue', 'Red'], reason: 'a quick touch swipe does not swap colors');

    await tester.tap(find.byTooltip('Red'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.penColor, 0xFFD93025, reason: 'a tap still picks the color');
  });

  testWidgets('swapping presets, 8-size and 12-color limits, and trash removal survive reopening', (tester) async {
    final twelveColors = [
      for (final (_, value) in DrawingPresets.pen.colors) value,
      0xFF112233, 0xFF223344, 0xFF334455, 0xFF445566, 0xFF556677,
    ];
    await open(tester, desktop, settings.copyWith(
      penPalette: twelveColors,
      penSizes: [3, 5, 8, 9, 10, 11, 12, 13],
    ));
    expect(BrushPresets.savedColorLimit, 12);
    expect(BrushPresets.savedSizeLimit, 8);
    expect(find.text('12 of 12 saved'), findsOneWidget);
    expect(find.text('8 of 8 saved'), findsOneWidget);
    expect(find.byKey(const ValueKey('add-color')), findsOneWidget);
    expect(find.byKey(const ValueKey('add-size')), findsNothing);
    expect(find.byTooltip('Quick color White'), findsNothing);

    await dragColor(tester, 6, 1, PointerDeviceKind.mouse);
    expect(row(tester).take(7), ['Dark ink', 'White', 'Red', 'Green', 'Purple', 'Orange', 'Blue']);
    expect(find.byTooltip('Quick color White'), findsOneWidget);
    expect(find.byTooltip('Quick color Orange'), findsOneWidget, reason: 'neighbors stay in the shaded box');
    expect(find.byTooltip('Quick color Blue'), findsNothing);

    final sizeStart = tester.getCenter(find.byKey(const ValueKey('drag-size-4')));
    final sizeEnd = tester.getCenter(find.byKey(const ValueKey('drag-size-1')));
    final sizeDrag = await tester.startGesture(sizeStart, kind: PointerDeviceKind.mouse);
    for (var i = 1; i <= 8; i++) {
      await sizeDrag.moveTo(Offset.lerp(sizeStart, sizeEnd, i / 8)!);
      await tester.pump();
    }
    await sizeDrag.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.penSizes, [3, 10, 8, 9, 5, 11, 12, 13]);

    Future<void> remove(String item) async {
      final start = tester.getCenter(find.byKey(ValueKey(item)));
      final gesture = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
      await gesture.moveBy(const Offset(0, -24));
      await tester.pump();
      final trash = find.byKey(const ValueKey('remove-preset'));
      expect(trash, findsOneWidget);
      await gesture.moveTo(tester.getCenter(trash));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      expect(trash, findsNothing);
    }

    await remove('drag-color-0');
    await remove('drag-size-0');
    expect(find.text('11 of 12 saved'), findsOneWidget);
    expect(find.text('7 of 8 saved'), findsOneWidget);
    expect(find.byKey(const ValueKey('add-color')), findsOneWidget);
    expect(find.byKey(const ValueKey('add-size')), findsOneWidget);
    final reloaded = DeviceSettings.fromJson(saved.toJson());
    expect(reloaded.penPresets.colors.take(6).map((entry) => entry.$1),
      ['White', 'Red', 'Green', 'Purple', 'Orange', 'Blue']);
    expect(reloaded.penPresets.sizes, [10, 8, 9, 5, 11, 12, 13]);
    expect(reloaded.penColor, DrawingPresets.darkInk, reason: 'removing a preset keeps the current brush');
    expect(reloaded.highlighterPresets.sizes, DrawingPresets.highlighter.sizes);
    await tester.tap(find.byKey(const ValueKey('add-size')));
    await tester.pump();
    expect(find.byKey(const ValueKey('add-size')), findsNothing);
    expect(saved.penSizes!.last, 3);
  });

  testWidgets('dropping onto empty box space is rejected and drags anchor where clicked', (tester) async {
    await open(tester, desktop, settings);
    final draggables = tester.widgetList<Draggable>(
      find.descendant(
        of: find.byType(DrawingStylePopover),
        matching: find.byWidgetPredicate((w) => w is Draggable),
      ),
    );
    expect(draggables, isNotEmpty);
    for (final d in draggables) {
      expect(d.dragAnchorStrategy, childDragAnchorStrategy);
    }

    final swatchRect = tester.getRect(find.byKey(const ValueKey('drag-color-0')));
    final grabPoint = swatchRect.center + const Offset(8, 6);
    final carry = await tester.startGesture(grabPoint, kind: PointerDeviceKind.mouse);
    await carry.moveBy(const Offset(20, 10));
    await tester.pump();
    final feedback = find.byWidgetPredicate(
      (w) => w is Material && w.type == MaterialType.circle && w.elevation == 6,
    );
    expect(feedback, findsOneWidget);
    final feedbackCenter = tester.getCenter(feedback);
    expect(feedbackCenter.dx, closeTo(swatchRect.center.dx + 20, 1.0));
    expect(feedbackCenter.dy, closeTo(swatchRect.center.dy + 10, 1.0));
    await carry.up();
    await tester.pump();

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    final before = row(tester);
    final firstRect = tester.getRect(find.byKey(const ValueKey('drag-color-0')));
    final lastRect = tester.getRect(find.byKey(const ValueKey('drag-color-4')));
    final emptySlot = lastRect.center + Offset(lastRect.width, 0);
    final drag = await tester.startGesture(firstRect.center, kind: PointerDeviceKind.mouse);
    for (var i = 1; i <= 8; i++) {
      await drag.moveTo(Offset.lerp(firstRect.center, emptySlot, i / 8)!);
      await tester.pump();
    }
    await drag.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(row(tester), before, reason: 'dropping on empty quick-box slot cancels cleanly');
  });

  testWidgets('6 quick colors sit on one row and 6 extra colors sit on one row at phone, tablet and desktop',
    (tester) async {
    final twelveColors = [
      for (final (_, value) in DrawingPresets.pen.colors) value,
      0xFF112233, 0xFF223344, 0xFF334455, 0xFF445566, 0xFF556677,
    ];
    for (final size in [phone, const Size(820, 1180), desktop]) {
      for (final position in [ToolPosition.bottom, ToolPosition.left]) {
        await open(tester, size, settings.copyWith(
          defaultToolPosition: position,
          penPalette: twelveColors,
          penSizes: [1.5, 3, 5, 8, 10, 12, 14, 16],
        ));
        expect(tester.takeException(), isNull, reason: 'no overflow at $size $position');
        final row1Ys = [for (var i = 0; i < 6; i++) tester.getCenter(find.byKey(ValueKey('drag-color-$i'))).dy];
        final row2Ys = [for (var i = 6; i < 12; i++) tester.getCenter(find.byKey(ValueKey('drag-color-$i'))).dy];
        for (final y in row1Ys) {
          expect(y, closeTo(row1Ys.first, 0.5), reason: 'all 6 quick colors on 1 row at $size $position');
        }
        for (final y in row2Ys) {
          expect(y, closeTo(row2Ys.first, 0.5), reason: 'all 6 extra colors on 1 row at $size $position');
        }
        expect(row2Ys.first, greaterThan(row1Ys.first), reason: 'extra colors below quick colors at $size $position');

        final sizeRow1Ys = [for (var i = 0; i < 4; i++) tester.getCenter(find.byKey(ValueKey('drag-size-$i'))).dy];
        final sizeRow2Ys = [for (var i = 4; i < 8; i++) tester.getCenter(find.byKey(ValueKey('drag-size-$i'))).dy];
        for (final y in sizeRow1Ys) {
          expect(y, closeTo(sizeRow1Ys.first, 0.5), reason: '4 quick sizes on 1 row at $size $position');
        }
        for (final y in sizeRow2Ys) {
          expect(y, closeTo(sizeRow2Ys.first, 0.5), reason: '4 extra sizes on 1 row at $size $position');
        }
      }
    }
  });

  testWidgets('the palette stays still while the pointer is past an edge and on release', (tester) async {
    final palette = find.byKey(const ValueKey('floating-palette'));
    final grip = find.byKey(const ValueKey('floating-palette-grip'));
    for (final size in [phone, const Size(820, 1180), desktop]) {
      await open(tester, size, settings);
      await tester.tap(find.byTooltip('Close presets'));
      await tester.pump();
      final original = tester.getRect(palette);
      final start = tester.getCenter(grip);
      final drag = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
      await drag.moveTo(Offset(2, start.dy));
      await tester.pump();
      final pinned = original.shift(Offset(15 - original.left, 0));
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.getRect(palette), pinned, reason: 'no bounce at $size');
      await drag.moveTo(Offset(12, start.dy));
      await tester.pump();
      expect(tester.getRect(palette), pinned, reason: 'still past the edge at $size');
      await drag.up();
      await tester.pumpAndSettle();
      expect(tester.getRect(palette), pinned, reason: 'released at $size');
    }
  });

  testWidgets('releasing a fast diagonal drag at the wall stops the palette there', (tester) async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Close presets'));
    await tester.pump();
    final palette = find.byKey(const ValueKey('floating-palette'));
    final grip = find.byKey(const ValueKey('floating-palette-grip'));
    final start = tester.getCenter(grip);
    final drag = await tester.startGesture(start);
    for (var i = 1; i <= 10; i++) {
      final time = Duration(milliseconds: i * 10);
      await drag.moveTo(Offset(4, start.dy + 6 * i), timeStamp: time);
      await tester.pump(const Duration(milliseconds: 10));
    }
    final atWall = tester.getRect(palette);
    expect(atWall.left, 15);
    await drag.up(timeStamp: const Duration(milliseconds: 101));
    await tester.pumpAndSettle();
    expect(tester.getRect(palette), atWall);
  });

  testWidgets('the grip stays reachable and dragging does not reach the canvas', (tester) async {
    final palette = find.byKey(const ValueKey('floating-palette'));
    final grip = find.byKey(const ValueKey('floating-palette-grip'));
    for (final size in [phone, const Size(834, 1112), desktop, const Size(375, 300)]) {
      await open(tester, size, size == desktop ? settings.copyWith(
        defaultToolPosition: ToolPosition.left,
        zoomGaugePosition: ZoomGaugePosition.right,
      ) : settings);
      await tester.tap(find.byTooltip('Close presets'));
      await tester.pump();
      final revision = core.navigationRevision();
      final original = tester.getRect(palette);
      await tester.fling(grip, const Offset(-260, -320), 1800);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final moved = tester.getRect(palette);
      expect(moved.top, lessThan(original.top), reason: 'the grip moves the palette at $size');
      expect((Offset.zero & size).contains(moved.topLeft), isTrue);
      expect((Offset.zero & size).contains(moved.bottomRight), isTrue);
      expect(moved.contains(tester.getCenter(grip)), isTrue);
      if (size == desktop) {
        final gauge = tester.getRect(find.byType(DepthGauge));
        await tester.drag(grip, Offset(size.width, gauge.center.dy - moved.center.dy));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final atEdge = tester.getRect(palette);
        expect(atEdge.right, closeTo(size.width - 15, 0.1));
        expect(atEdge.overlaps(gauge), isTrue);
      }
      expect(core.canUndo(), isFalse);
      expect(core.navigationRevision(), revision);
      await tapDockTool(tester, 'Select');
      await tester.pump();
      expect(palette, findsNothing);
      await tapDockTool(tester, 'Highlighter');
      await tester.pump();
      expect(find.byTooltip('Quick color Yellow'), findsOneWidget);
      await tapDockTool(tester, 'Hand');
      await tester.pump();
      expect(palette, findsNothing);
    }
  });

  testWidgets('only the painted palette intercepts canvas input', (tester) async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Close presets'));
    await tester.pump();
    final palette = tester.getRect(find.byKey(const ValueKey('floating-palette')));
    await tester.tapAt(palette.center);
    await tester.pump();
    expect(core.canUndo(), isFalse);

    final inside = await tester.startGesture(palette.topLeft + const Offset(14, 14), kind: PointerDeviceKind.stylus);
    await inside.moveBy(const Offset(0, 16));
    await inside.up();
    await tester.pump();
    expect(core.canUndo(), isFalse);

    final corner = palette.topLeft + const Offset(3, 3);
    final stroke = await tester.startGesture(corner, kind: PointerDeviceKind.stylus);
    await tester.pump();
    await stroke.moveBy(const Offset(0, 16));
    await tester.pump();
    await stroke.up();
    await tester.pump();
    expect(core.canUndo(), isTrue);
  });

  test('new preset rows preserve empty lists and validate saved sizes', () {
    final read = DeviceSettings.fromJson({
      'paletteVersion': 2,
      'penPalette': [],
      'penSizes': [],
      'highlighterSizes': [20, 20.0, double.nan, 4, 49, 12, 32],
    });
    expect(read.penPresets.colors, isEmpty);
    expect(read.penPresets.sizes, isEmpty);
    expect(read.highlighterPresets.sizes, [20, 12, 32]);
    expect(DeviceSettings.fromJson(read.toJson()).penPresets.colors, isEmpty);
  });

  test('a saved row drops bad and repeated entries and never loses a built-in color', () {
    final read = DeviceSettings.fromJson({
      'penPalette': [0xFFD93025, 'blue', 0xFFD93025, 0x003D9CCC, 0xFF3D9CCC],
      'penColor': 0xFF3D9CCC,
    });
    final names = [for (final (name, _) in read.penPresets.colors) name];
    expect(names.first, 'Red');
    expect(names[1], 'Custom #3D9CCC');
    expect(names.toSet(), {for (final (name, _) in DrawingPresets.pen.colors) name}..add('Custom #3D9CCC'));
    expect(names.length, DrawingPresets.pen.colors.length + 1);
    expect(read.penColor, 0xFF3D9CCC);
    expect(DeviceSettings.fromJson({'penColor': 0xFF3D9CCC}).penColor, DrawingPresets.pen.defaultColor,
      reason: 'a custom color with no saved row falls back');
  });

  test('a flush header leaves the palette clear of the safe area and the top toolbar', () {
    const padding = EdgeInsets.fromLTRB(12, 24, 16, 34);
    for (final flush in [false, true]) {
      for (final size in [phone, desktop]) {
        for (final position in ToolPosition.values) {
          final layout = CanvasChromeLayout(
            viewport: size, pages: false, flushHeader: flush, padding: padding, titleWidth: 120,
            toolPosition: position, gaugePosition: ZoomGaugePosition.off, rtl: false,
            minimapVisible: false, minimapPosition: MinimapPosition.off,
            inspectorOpen: false, embedsOverTools: false,
          );
          final why = 'flush=$flush $size $position';
          expect(layout.paletteInsets, const EdgeInsets.fromLTRB(20, 32, 24, 42), reason: why);
          expect(layout.paletteField, Size(size.width - 44, size.height - 74), reason: why);
          if (position == ToolPosition.top) {
            expect(layout.paletteInsets.top + layout.paletteInitialPosition.dy,
                greaterThanOrEqualTo(layout.clearTop), reason: why);
          }
        }
      }
    }
  });

  testWidgets('floating palette keeps a compact bottom grip at every edge',
    (tester) async {
    final palette = find.byKey(const ValueKey('floating-palette'));
    final grip = find.byKey(const ValueKey('floating-palette-grip'));
    for (final size in [phone, const Size(820, 1180), desktop]) {
      await open(tester, size, settings);
      await tester.tap(find.byTooltip('Close presets'));
      await tester.pump();

      void checkGrip() {
        final panel = tester.getRect(palette);
        final handle = tester.getRect(grip);
        expect(handle.bottomCenter, panel.bottomCenter);
        expect(handle.height, lessThanOrEqualTo(16));
        expect(panel.bottom - tester.getBottomLeft(find.byTooltip('Quick size 8 px')).dy, closeTo(16, 1));
        expect(grip.hitTestable(), findsOneWidget);
      }
      checkGrip();
      await tester.drag(grip, Offset(size.width, 0));
      await tester.pumpAndSettle();
      checkGrip();
      await tester.drag(grip, Offset(-size.width, 0));
      await tester.pumpAndSettle();
      checkGrip();
      await tester.drag(grip, Offset(size.width * .22, 0));
      await tester.pumpAndSettle();
      await tester.drag(grip, Offset(0, -size.height));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final atTop = tester.getRect(palette);
      expect(atTop.top, closeTo(15, 0.5), reason: 'reaches top safe edge at $size');
      checkGrip();
      expect(find.byKey(const ValueKey('inspector-button')).hitTestable(), findsOneWidget,
        reason: 'top bar stays hit-testable outside palette at $size');

      await tester.drag(grip, Offset(0, size.height));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final atBottom = tester.getRect(palette);
      expect(atBottom.bottom, closeTo(size.height - 15, 0.5), reason: 'reaches bottom safe edge at $size');
      checkGrip();
      await tester.ensureVisible(find.byTooltip('Redo'));
      await tester.pump();
      expect(find.byTooltip('Redo').hitTestable(), findsOneWidget,
        reason: 'dock stays hit-testable outside palette at $size');
    }
  });

  test('legacy and v2 profiles safely truncate palettes past 12 colors and sizes past 8', () {
    final fifteenColors = [for (var i = 0; i < 15; i++) 0xFF100000 + i * 0x001111];
    final tenSizes = [1.5, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0];
    final v2 = DeviceSettings.fromJson({
      'paletteVersion': 2,
      'penPalette': fifteenColors,
      'penSizes': tenSizes,
    });
    expect(v2.penPresets.colors.length, 12);
    expect(v2.penPresets.colors.map((e) => e.$2), fifteenColors.take(12));
    expect(v2.penPresets.sizes.length, 8);
    expect(v2.penPresets.sizes, tenSizes.take(8));

    final legacyOver = DeviceSettings.fromJson({
      'penPalette': fifteenColors,
    });
    expect(legacyOver.penPresets.colors.length, 12);
    expect(legacyOver.penPresets.colors.map((e) => e.$2), fifteenColors.take(12));

    final legacyFill = DeviceSettings.fromJson({
      'penPalette': [for (var i = 0; i < 8; i++) 0xFF200000 + i * 0x001111],
    });
    expect(legacyFill.penPresets.colors.length, 12);
  });

  testWidgets('dock More options toggles Floating palette on Pen and Highlighter and hides for Eraser/Select/Hand',
      (tester) async {
    Future<void> pumpCanvas(Size size, DeviceSettings start, {ThemeData? theme}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      saved = start;
      await tester.pumpWidget(const SizedBox.shrink());
      core.loadScene(seed: BigInt.zero, strokes: 0);
      await tester.pumpWidget(MaterialApp(
        theme: theme ?? CanvelisTheme.light(),
        home: CanvasScreen(
          inkLayer: false,
          settings: start,
          onUpdateSettings: (next) async => saved = next,
        ),
      ));
      await tester.pump();
    }

    await pumpCanvas(desktop, settings);
    expect(find.byKey(const ValueKey('floating-palette')), findsOneWidget);
    final moreBtn = find.byKey(const ValueKey('dock-more-options'));
    expect(moreBtn, findsOneWidget);

    await tester.tap(moreBtn);
    await tester.pump();
    expect(find.byType(DockMoreOptionsPopover), findsOneWidget);
    expect(find.bySemanticsLabel('Add image'), findsOneWidget);
    expect(find.text('Add PDF'), findsNothing, reason: 'copies need a Canvelis folder');
    final sw = find.byKey(const ValueKey('floating-palette-switch'));
    expect(sw, findsOneWidget);
    expect(tester.widget<Switch>(find.descendant(of: sw, matching: find.byType(Switch))).value, isTrue);

    await tester.tap(moreBtn);
    await tester.pump();
    expect(find.byType(DockMoreOptionsPopover), findsNothing);

    await tester.tap(moreBtn);
    await tester.pump();
    expect(find.byType(DockMoreOptionsPopover), findsOneWidget);
    await tester.tapAt(const Offset(200, 200));
    await tester.pump();
    expect(find.byType(DockMoreOptionsPopover), findsNothing);

    await tester.tap(moreBtn);
    await tester.pump();
    expect(find.byType(DockMoreOptionsPopover), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(DockMoreOptionsPopover), findsNothing);

    await tester.tap(moreBtn);
    await tester.pump();
    await tester.tap(sw);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.floatingPaletteVisible, isFalse);
    expect(find.byKey(const ValueKey('floating-palette')), findsNothing);

    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.byType(DockMoreOptionsPopover), findsNothing);
    expect(find.byType(DrawingStylePopover), findsOneWidget);

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(find.byKey(const ValueKey('floating-palette')), findsNothing);

    await pumpCanvas(desktop, DeviceSettings.fromJson(saved.toJson()));
    expect(find.byKey(const ValueKey('floating-palette')), findsNothing);
    await tester.tap(moreBtn);
    await tester.pump();
    expect(tester.widget<Switch>(find.descendant(of: sw, matching: find.byType(Switch))).value, isFalse);
    await tester.tap(sw);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.floatingPaletteVisible, isTrue);
    expect(find.byKey(const ValueKey('floating-palette')), findsOneWidget);

    for (final tip in ['Eraser', 'Select', 'Hand']) {
      await tester.tap(find.byTooltip(tip));
      await tester.pump();
      expect(find.byKey(const ValueKey('floating-palette')), findsNothing, reason: '$tip hides floating palette');
    }
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(find.byKey(const ValueKey('floating-palette')), findsOneWidget);
  });

  testWidgets('dock More options icon matches edge orientation and fits phone, tablet, and desktop in light and dark',
      (tester) async {
    for (final (pos, icon) in [
      (ToolPosition.bottom, Icons.more_horiz),
      (ToolPosition.top, Icons.more_horiz),
      (ToolPosition.left, Icons.more_vert),
      (ToolPosition.right, Icons.more_vert),
    ]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = desktop;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const SizedBox.shrink());
      core.loadScene(seed: BigInt.zero, strokes: 0);
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: CanvasScreen(
          inkLayer: false,
          settings: settings.copyWith(defaultToolPosition: pos),
        ),
      ));
      await tester.pump();
      final moreBtn = find.byKey(const ValueKey('dock-more-options'));
      expect(find.descendant(of: moreBtn, matching: find.byIcon(icon)), findsOneWidget, reason: '$pos');
    }

    for (final size in [phone, const Size(820, 1180), desktop]) {
      for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(const SizedBox.shrink());
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await tester.pumpWidget(MaterialApp(
          theme: theme,
          home: CanvasScreen(inkLayer: false, settings: settings),
        ));
        await tester.pump();
        final moreBtn = find.byKey(const ValueKey('dock-more-options'));
        await tester.ensureVisible(moreBtn);
        await tester.pump();
        expect(tester.getSize(moreBtn), const Size.square(44));
        expect(moreBtn.hitTestable(), findsOneWidget);
        await tester.tap(moreBtn);
        await tester.pump();
        final menu = find.byType(DockMoreOptionsPopover);
        expect(menu, findsOneWidget);
        final menuRect = tester.getRect(menu);
        expect(menuRect.left, greaterThanOrEqualTo(0), reason: '$size ${theme.brightness}');
        expect(menuRect.top, greaterThanOrEqualTo(0), reason: '$size ${theme.brightness}');
        expect(menuRect.right, lessThanOrEqualTo(size.width), reason: '$size ${theme.brightness}');
        expect(menuRect.bottom, lessThanOrEqualTo(size.height), reason: '$size ${theme.brightness}');
        expect(tester.getSize(find.byKey(const ValueKey('floating-palette-switch'))).height, 32);
        expect(tester.takeException(), isNull, reason: '$size ${theme.brightness}');
      }
    }
  });

  testWidgets('dock More options menu opens anchored directly to the three-dots button across all dock positions and RTL',
      (tester) async {
    Future<({Rect dock, Rect more, Rect menu})> openMoreAt(
      Size size,
      ToolPosition pos, {
      TextDirection direction = TextDirection.ltr,
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const SizedBox.shrink());
      core.loadScene(seed: BigInt.zero, strokes: 0);
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: Directionality(
          textDirection: direction,
          child: CanvasScreen(
            inkLayer: false,
            settings: settings.copyWith(defaultToolPosition: pos),
          ),
        ),
      ));
      await tester.pump();
      final moreBtn = find.byKey(const ValueKey('dock-more-options'));
      await tester.ensureVisible(moreBtn);
      await tester.pump();
      await tester.tap(moreBtn);
      await tester.pump();
      expect(find.byType(DockMoreOptionsPopover), findsOneWidget);
      return (
        dock: tester.getRect(find.byType(CanvasDock)),
        more: tester.getRect(moreBtn),
        menu: tester.getRect(find.byType(DockMoreOptionsPopover)),
      );
    }

    final top = await openMoreAt(desktop, ToolPosition.top);
    expect(top.menu.top, greaterThanOrEqualTo(top.dock.bottom));
    expect(top.menu.right, closeTo(top.more.right, 1.0));
    expect(top.menu.center.dx, greaterThan(top.dock.center.dx));

    final bottom = await openMoreAt(desktop, ToolPosition.bottom);
    expect(bottom.menu.bottom, lessThanOrEqualTo(bottom.dock.top));
    expect(bottom.menu.right, closeTo(bottom.more.right, 1.0));
    expect(bottom.menu.center.dx, greaterThan(bottom.dock.center.dx));

    const tablet = Size(820, 1000);
    final tabletLeft = await openMoreAt(tablet, ToolPosition.left);
    expect(tabletLeft.dock.bottom + 8 + tabletLeft.menu.height, greaterThan(tablet.height));
    expect(tabletLeft.menu.left, tabletLeft.dock.right + 8);
    expect(tabletLeft.menu.bottom, closeTo(tabletLeft.more.bottom, 1.0));

    final tabletRight = await openMoreAt(tablet, ToolPosition.right);
    expect(tabletRight.menu.right, tabletRight.dock.left - 8);
    expect(tabletRight.menu.bottom, closeTo(tabletRight.more.bottom, 1.0));

    final justFits = Size(tablet.width, tabletLeft.dock.height + 2 * (8 + tabletLeft.menu.height + 8));
    final justShort = Size(tablet.width, justFits.height - 1);
    for (final pos in [ToolPosition.left, ToolPosition.right]) {
      final leftSide = pos == ToolPosition.left;
      for (final height in [1040.0, 1084.0]) {
        final beside = await openMoreAt(Size(tablet.width, height), pos);
        expect(beside.menu.bottom, closeTo(beside.more.bottom, 1.0));
        expect(leftSide ? beside.menu.left : beside.menu.right, leftSide ? beside.dock.right + 8 : beside.dock.left - 8);
      }
      for (final direction in TextDirection.values) {
        final short = await openMoreAt(justShort, pos, direction: direction);
        expect(short.dock.bottom + 8 + short.menu.height, greaterThan(justShort.height - 8));
        expect(short.menu.bottom, short.more.bottom);
        expect(leftSide ? short.menu.left : short.menu.right, leftSide ? short.dock.right + 8 : short.dock.left - 8);

        final edge = await openMoreAt(justFits, pos, direction: direction);
        expect(edge.menu.top, edge.dock.bottom + 8);
        expect(edge.menu.bottom, justFits.height - 8);
        expect(leftSide ? edge.menu.left : edge.menu.right, leftSide ? edge.dock.left : edge.dock.right);
      }
    }

    const tall = Size(820, 1560);
    final left = await openMoreAt(tall, ToolPosition.left);
    expect(left.menu.top, greaterThanOrEqualTo(left.dock.bottom));
    expect(left.menu.left, closeTo(left.dock.left, 1.0));

    final right = await openMoreAt(tall, ToolPosition.right);
    expect(right.menu.top, greaterThanOrEqualTo(right.dock.bottom));
    expect(right.menu.right, closeTo(right.dock.right, 1.0));

    final besideLeft = await openMoreAt(desktop, ToolPosition.left);
    expect(besideLeft.menu.left, besideLeft.dock.right + 8);
    expect(besideLeft.menu.bottom, closeTo(besideLeft.more.bottom, 1.0));

    final besideRight = await openMoreAt(desktop, ToolPosition.right);
    expect(besideRight.menu.right, besideRight.dock.left - 8);
    expect(besideRight.menu.bottom, closeTo(besideRight.more.bottom, 1.0));

    final shortLeft = await openMoreAt(const Size(900, 500), ToolPosition.left);
    expect(shortLeft.menu.left, greaterThanOrEqualTo(shortLeft.dock.right));
    expect(shortLeft.menu.bottom, lessThanOrEqualTo(500 - 8));
    expect(shortLeft.menu.top, greaterThanOrEqualTo(8));

    final topRtl = await openMoreAt(desktop, ToolPosition.top, direction: TextDirection.rtl);
    expect(topRtl.menu.top, greaterThanOrEqualTo(topRtl.dock.bottom));
    expect(topRtl.menu.left, closeTo(topRtl.more.left, 1.0));

    final bottomRtl = await openMoreAt(desktop, ToolPosition.bottom, direction: TextDirection.rtl);
    expect(bottomRtl.menu.bottom, lessThanOrEqualTo(bottomRtl.dock.top));
    expect(bottomRtl.menu.left, closeTo(bottomRtl.more.left, 1.0));
  });
}
