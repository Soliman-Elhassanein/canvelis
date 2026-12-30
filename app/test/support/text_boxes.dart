import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/embeds/embed_clipboard.dart' show PageClipboard;
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> loadTextFonts() async {
  for (final (family, files) in [
    ('InstrumentSans', ['InstrumentSans-Regular', 'InstrumentSans-Medium', 'InstrumentSans-SemiBold', 'InstrumentSans-Bold']),
    ('IBMPlexSansArabic', ['IBMPlexSansArabic-Regular', 'IBMPlexSansArabic-Bold']),
    ('IBMPlexMono', ['IBMPlexMono-Regular']),
  ]) {
    final loader = FontLoader(family);
    for (final file in files) {
      loader.addFont(rootBundle.load('assets/fonts/$file.ttf'));
    }
    await loader.load();
  }
  await (FontLoader('MaterialIcons')..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
}

final _shot = GlobalKey();
double _uiScale = 1;

Future<void> openCanvas(WidgetTester tester, {Size size = const Size(1280, 800), double uiScale = 1, bool dark = false,
    bool blank = true, PageClipboard? pageClipboard, Autosave? autosave, DeviceSettings settings = const DeviceSettings(), double ratio = 1,
    RunRecords? records, SealedPage Function(String) startVisual = SealedPage.new}) async {
  if (blank) core.newCanvas();
  _uiScale = uiScale;
  tester.view
    ..physicalSize = size * ratio
    ..devicePixelRatio = ratio;
  addTearDown(tester.view.reset);
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
    builder: (_, child) => RepaintBoundary(key: _shot, child: AppScaleWrapper(scale: uiScale, child: child!)),
    home: CanvasScreen(inkLayer: false, pageClipboard: pageClipboard, startVisual: startVisual, records: records, autosave: autosave, settings: settings),
  ));
  await frames(tester);
}

Future<void> frames(WidgetTester tester, [int count = 4]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<ui.Image> look(WidgetTester tester, {double ratio = 1}) async {
  final boundary = _shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  return (await tester.runAsync(() => boundary.toImage(pixelRatio: ratio)))!;
}

Future<void> keep(WidgetTester tester, String name, {double ratio = 1}) async {
  final folder = Platform.environment['TEXT_BOX_PICTURES'];
  if (folder == null) return;
  final image = await look(tester, ratio: ratio);
  final png = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.png)))!;
  image.dispose();
  File('$folder/$name.png').writeAsBytesSync(png.buffer.asUint8List());
}

Duration _clock = Duration.zero;

Future<void> press(WidgetTester tester, Offset at, {Offset? to, int times = 1, PointerDeviceKind kind = PointerDeviceKind.mouse}) async {
  _clock += const Duration(seconds: 1);
  for (var i = 0; i < times; i++) {
    final pointer = TestPointer(20 + i, kind);
    await tester.sendEventToBinding(pointer.down(at, timeStamp: _clock += const Duration(milliseconds: 90)));
    await tester.pump(const Duration(milliseconds: 16));
    if (to != null) {
      for (final part in [0.5, 1.0]) {
        await tester.sendEventToBinding(pointer.move(Offset.lerp(at, to, part)!, timeStamp: _clock += const Duration(milliseconds: 16)));
        await tester.pump(const Duration(milliseconds: 16));
      }
    }
    await tester.sendEventToBinding(pointer.up(timeStamp: _clock += const Duration(milliseconds: 60)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await frames(tester);
}

Future<void> key(WidgetTester tester, LogicalKeyboardKey key, {bool control = false}) async {
  if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await frames(tester);
}

Future<void> openPageMenu(WidgetTester tester) async {
  final tools = find.byTooltip(RegExp('^Tools,'));
  if (tools.evaluate().isNotEmpty) {
    await tester.tap(tools);
    await frames(tester);
    final more = find.text('More options');
    await tester.ensureVisible(more);
    await tester.tap(more);
  } else {
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
  }
  await frames(tester);
  expect(find.text('Continuous'), findsNothing);
  await tester.tap(find.byKey(const ValueKey('dock-page')));
  await frames(tester);
}

Future<void> type(WidgetTester tester, String text) async {
  tester.testTextInput.updateEditingValue(
      TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length)));
  await frames(tester);
}

final field = find.byType(TextField);

core.EmbedFrame onlyText(WidgetTester tester) {
  final size = tester.view.physicalSize / tester.view.devicePixelRatio / _uiScale;
  return core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero).pinnedEmbeds.single;
}

core.EmbedListItem? get listedText => core.listEmbeds().singleOrNull;

int addText(String text, {Offset at = const Offset(200, 100), double width = 420, Color color = darkTextColor, double size = 20}) {
  final layout = TextBoxLayout(text, color: color, size: size, width: width);
  expect(core.startText(x: at.dx, y: at.dy), isTrue);
  final id = core.addStyledText(text: text, color: color.toARGB32(), size: size, wrap: 0, width: layout.box.width, height: layout.box.height);
  layout.dispose();
  return id!;
}
