import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/text_box.dart';
import 'package:canvelis/canvas/render/text_boxes.dart';
import 'package:canvelis/canvas/render/typed_page_layout.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart';
import '../../support/render_frames.dart' show infinite, page, paged, pinned;
import '../../support/text_boxes.dart';

const _view = Size(800, 600);
const _ink = Color(0xFF111111);
const _paper = Color(0xFFFFFFFF);
const _line = Color(0xFFCCCCCC);
const _subtle = Color(0xFF666666);

class _FixedHolder implements PictureHolder {
  _FixedHolder(this.bytes);

  @override
  int bytes;

  @override
  void letGo(Kept rank, int bytes) {}
}

core.EmbedFrame _textFrame(int id, {double x = 16, double y = 16, double width = 160, double height = 60}) =>
    core.EmbedFrame(
      id: id,
      name: 'Box $id',
      assetId: 0,
      textStamp: 1,
      kind: core.EmbedKind.text,
      pageWidth: width,
      damaged: false,
      selected: false,
      fullLength: false,
      seeThrough: true,
      rect: Float64List.fromList([x, y, width, height]),
    );

core.EmbedFrame _pageFrame(int id, {double x = 16, double y = 16, double width = 540, double height = 160}) =>
    core.EmbedFrame(
      id: id,
      name: 'Page $id',
      assetId: 0,
      textStamp: 1,
      kind: core.EmbedKind.page,
      pageWidth: width,
      damaged: false,
      selected: false,
      fullLength: false,
      seeThrough: false,
      rect: Float64List.fromList([x, y, width, height]),
    );

List<core.EmbedFrame> _crowd({Offset shift = Offset.zero}) => [
  for (var i = 0; i < 144; i++)
    _textFrame(
      i,
      x: i % 12 * 65.0 + shift.dx,
      y: i ~/ 12 * 45.0 + shift.dy,
      width: 60,
      height: 35,
    ),
];

core.TextEmbed _readTextBody(int id) =>
    core.TextEmbed(text: '**Box** $id\nwords', color: 0xFF000000, size: 20, wrap: 0, stamp: 1);

core.TypedPageOut _readPageBody(int id) => core.TypedPageOut(
  text: '# Page $id\n\nBody copy for page $id.',
  images: Uint32List(0),
  paperWidthMm: id.isOdd ? PageSizePreset.a4.shortMm : null,
  paperHeightMm: id.isOdd ? PageSizePreset.a4.longMm : null,
  stamp: 1,
);

TypedPageLayout _pageOf(TextBoxes texts, core.EmbedFrame frame, {Color ink = _ink, Color paper = _paper, Color? sheet, Color line = _line, Color subtle = _subtle}) =>
    texts.pageOf(frame, ink: ink, paper: paper, sheetColor: sheet ?? paper, lineColor: line, subtleInk: subtle)!;

TypedPageLayout _presenterPageOf(FlutterPresenter presenter, core.EmbedFrame frame) => _pageOf(
  presenter.texts,
  frame,
  ink: presenter.pageInk,
  paper: presenter.pagePaper,
  sheet: presenter.pageSheet,
  line: presenter.pageLine,
  subtle: presenter.pageSubtleInk,
);

Future<Uint8List> _imageBytes(ui.Image image) async {
  final bytes = (await image.toByteData())!.buffer.asUint8List();
  image.dispose();
  return bytes;
}

Future<Uint8List> _shotTexts(TextBoxes texts, List<core.EmbedFrame> frames) async {
  final recorder = ui.PictureRecorder();
  texts.paint(Canvas(recorder)..clipRect(Offset.zero & _view), frames, _view, 1);
  final picture = recorder.endRecording();
  final image = await picture.toImage(_view.width.toInt(), _view.height.toInt());
  picture.dispose();
  return _imageBytes(image);
}

Future<Uint8List> _paintPresenter(FlutterPresenter presenter, core.FrameOut frame) async {
  final recorder = ui.PictureRecorder();
  presenter.update(frame);
  presenter.paint(Canvas(recorder)..clipRect(Offset.zero & _view), frame, pixelRatio: 1);
  final picture = recorder.endRecording();
  final image = await picture.toImage(_view.width.toInt(), _view.height.toInt());
  picture.dispose();
  return _imageBytes(image);
}

FlutterPresenter _makePresenter(PictureMemory memory) {
  final embeds = EmbedImages((_) => null, memory: memory);
  final presenter = FlutterPresenter(embeds: embeds)..viewport = _view;
  addTearDown(presenter.dispose);
  addTearDown(embeds.dispose);
  return presenter;
}

int _addPageEmbed(String text, {double x = 16, double y = 16, double width = 540, double height = 160}) =>
    core.addTypedPage(name: 'Page', text: text, images: const [], rect: [x, y, width, height])!;

FlutterPresenter _presenterOf(WidgetTester tester) =>
    tester.widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<CanvasPainter>()
        .single
        .presenter as FlutterPresenter;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('frame with text A, image, text B keeps both A and B on foreground warning', (tester) async => tester.runAsync(() async {
    core.newCanvas();
    final idA = addText('Box A', at: const Offset(16, 16), width: 160);
    final idB = addText('Box B', at: const Offset(320, 16), width: 160);
    final idC = addText('Box C', at: const Offset(16, 120), width: 160);
    final memory = PictureMemory();
    final presenter = _makePresenter(memory);

    final frameA = _textFrame(idA, x: 16, y: 16);
    final frameB = _textFrame(idB, x: 320, y: 16);
    final frameC = _textFrame(idC, x: 16, y: 120);

    final baselineC = await _paintPresenter(presenter, infinite(const [], images: [frameC]));
    await _paintPresenter(
      presenter,
      infinite(const [], images: [frameA, pinned(999, 0, [200, 20, 80, 80]), frameB]),
    );

    final layoutA = presenter.texts.of(frameA)!;
    final layoutB = presenter.texts.of(frameB)!;
    final layoutC = presenter.texts.of(frameC)!;
    expect(presenter.texts.debugKeptTextCount, 3);

    memory.relieve(hidden: false);
    expect(presenter.texts.debugKeptTextCount, 2);
    expect(identical(presenter.texts.of(frameA), layoutA), isTrue);
    expect(identical(presenter.texts.of(frameB), layoutB), isTrue);
    expect(identical(presenter.texts.of(frameC), layoutC), isFalse);

    final reentryC = await _paintPresenter(presenter, infinite(const [], images: [frameC]));
    expect(presenter.texts.debugKeptTextCount, 3);
    expect(reentryC, baselineC);
  }));

  testWidgets('frame with two typed pages keeps both on foreground warning', (tester) async => tester.runAsync(() async {
    core.newCanvas();
    final id1 = _addPageEmbed('# Page 1\n\nFirst page.');
    final id2 = _addPageEmbed('# Page 2\n\nSecond page.', y: 200);
    final id3 = _addPageEmbed('# Page 3\n\nOffscreen page.', y: 420);
    final memory = PictureMemory();
    final presenter = _makePresenter(memory);

    final frame1 = _pageFrame(id1);
    final frame2 = _pageFrame(id2, y: 200);
    final frame3 = _pageFrame(id3, y: 420);

    final baseline3 = await _paintPresenter(presenter, infinite(const [], images: [frame3]));
    await _paintPresenter(presenter, infinite(const [], images: [frame1, frame2]));

    final layout1 = _presenterPageOf(presenter, frame1);
    final layout2 = _presenterPageOf(presenter, frame2);
    final layout3 = _presenterPageOf(presenter, frame3);
    expect(presenter.texts.debugKeptPageCount, 3);

    memory.relieve(hidden: false);
    expect(presenter.texts.debugKeptPageCount, 2);
    expect(identical(_presenterPageOf(presenter, frame1), layout1), isTrue);
    expect(identical(_presenterPageOf(presenter, frame2), layout2), isTrue);
    expect(identical(_presenterPageOf(presenter, frame3), layout3), isFalse);

    final reentry3 = await _paintPresenter(presenter, infinite(const [], images: [frame3]));
    expect(reentry3, baseline3);

    await _paintPresenter(
      presenter,
      paged([
        page(1, [0, 0, 640, 300], const [], images: [frame1]),
        page(2, [0, 320, 640, 600], const [], images: [frame2]),
      ]),
    );
    memory.relieve(hidden: false);
    expect(presenter.texts.debugKeptPageCount, 2);
    expect(identical(_presenterPageOf(presenter, frame1), layout1), isTrue);
    expect(identical(_presenterPageOf(presenter, frame2), layout2), isTrue);
  }));

  testWidgets('panning onto a blank or photo-only frame releases old layouts and preserves typed editor', (tester) async => tester.runAsync(() async {
    core.newCanvas();
    final idA = addText('Old box', at: const Offset(16, 16), width: 160);
    final idTyped = addText('Typed box', at: const Offset(220, 16), width: 160);
    final pageId = _addPageEmbed('# Old page\n\nBody.', y: 120, height: 180);
    final memory = PictureMemory();
    final presenter = _makePresenter(memory);

    final frameA = _textFrame(idA);
    final typedFrame = _textFrame(idTyped, x: 220);
    final pageFrame = _pageFrame(pageId, y: 120, height: 180);

    await _paintPresenter(presenter, infinite(const [], images: [frameA, pageFrame]));
    expect(presenter.texts.debugKeptTextCount, 1);
    expect(presenter.texts.debugKeptPageCount, 1);

    await _paintPresenter(presenter, infinite(const []));
    memory.relieve(hidden: false);
    expect(presenter.texts.debugKeptTextCount, 0);
    expect(presenter.texts.debugKeptPageCount, 0);

    await _paintPresenter(presenter, infinite(const [], images: [frameA, pageFrame]));
    expect(presenter.texts.debugKeptTextCount, 1);
    expect(presenter.texts.debugKeptPageCount, 1);
    await _paintPresenter(presenter, infinite(const [], images: [pinned(999, 0, [20, 20, 100, 100])]));
    memory.relieve(hidden: false);
    expect(presenter.texts.debugKeptTextCount, 0);
    expect(presenter.texts.debugKeptPageCount, 0);

    final typedLayout = presenter.texts.of(typedFrame)!;
    presenter.texts.typed = idTyped;
    await _paintPresenter(presenter, infinite(const []));
    memory.relieve(hidden: false);
    expect(presenter.texts.debugKeptTextCount, 1);
    expect(presenter.texts.typed, idTyped);
    expect(identical(presenter.texts.of(typedFrame), typedLayout), isTrue);

    memory.relieve(hidden: true);
    expect(presenter.texts.debugKeptTextCount, 1);
    expect(presenter.texts.typed, idTyped);
    expect(identical(presenter.texts.of(typedFrame), typedLayout), isTrue);
  }));

  testWidgets('onWarning ignores room(), queries visible only when needed, handles kind changes, and honors hidden and direct relief', (tester) async => tester.runAsync(() async {
    var visibleFrames = <core.EmbedFrame>[];
    var visibleCalls = 0;
    var textReads = 0;
    var pageReads = 0;
    final memory = PictureMemory(limit: 1024)..join(_FixedHolder(768));
    final texts = TextBoxes(
      memory: memory,
      read: (id) {
        textReads++;
        return _readTextBody(id);
      },
      readPage: (id) {
        pageReads++;
        return _readPageBody(id);
      },
      visible: () {
        visibleCalls++;
        return visibleFrames;
      },
    );

    memory.relieve(hidden: false);
    expect(visibleCalls, 0);

    final text0 = _textFrame(0);
    final text1 = _textFrame(1);
    final textTyped = _textFrame(2);
    final page1 = _pageFrame(1);
    final page3 = _pageFrame(3);
    final layout0 = texts.of(text0)!;
    final layout1 = texts.of(text1)!;
    final layoutTyped = texts.of(textTyped)!;
    final pageLayout1 = _pageOf(texts, page1);
    final pageLayout3 = _pageOf(texts, page3);
    texts.typed = 2;
    expect((textReads, pageReads), (3, 2));

    memory.room(512, Kept.shown);
    expect(visibleCalls, 0);
    expect(texts.debugKeptTextCount, 3);
    expect(texts.debugKeptPageCount, 2);

    visibleFrames = [text0, page1];
    memory.relieve(hidden: false);
    expect(visibleCalls, 1);
    expect(texts.debugKeptTextCount, 2);
    expect(texts.debugKeptPageCount, 1);
    expect(identical(texts.of(text0), layout0), isTrue);
    expect(identical(texts.of(text1), layout1), isFalse);
    expect(identical(texts.of(textTyped), layoutTyped), isTrue);
    expect(identical(_pageOf(texts, page1), pageLayout1), isTrue);
    expect(identical(_pageOf(texts, page3), pageLayout3), isFalse);

    memory.relieve(hidden: true);
    expect(visibleCalls, 1);
    expect(texts.debugKeptTextCount, 1);
    expect(texts.debugKeptPageCount, 0);
    expect(identical(texts.of(textTyped), layoutTyped), isTrue);

    memory.resume();
    texts.relieve();
    expect(texts.debugKeptTextCount, 1);
    expect(texts.typed, 2);
    expect(identical(texts.of(textTyped), layoutTyped), isTrue);

    texts.typed = null;
    texts.relieve();
    expect(texts.debugKeptTextCount, 0);
    expect(texts.debugKeptPageCount, 0);

    texts.of(text0);
    texts.dispose();
    expect(texts.debugKeptTextCount, 0);
    expect(texts.debugKeptPageCount, 0);

    final standalone = TextBoxes(read: _readTextBody, readPage: _readPageBody);
    final standaloneText = _textFrame(10);
    final standaloneTyped = _textFrame(11);
    final keptStandalone = standalone.of(standaloneTyped)!;
    standalone.of(standaloneText);
    standalone.typed = 11;
    standalone.memory.relieve(hidden: false);
    expect(standalone.debugKeptTextCount, 1);
    expect(identical(standalone.of(standaloneTyped), keptStandalone), isTrue);
    standalone.dispose();
    expect(standalone.debugKeptTextCount, 0);
  }));

  testWidgets('crowded text layer retains covered layouts while visible and releases both when hidden or empty', (tester) async => tester.runAsync(() async {
    var reads = 0;
    var visibleFrames = _crowd();
    final texts = TextBoxes(
      read: (id) {
        reads++;
        return _readTextBody(id);
      },
      visible: () => visibleFrames,
    );
    addTearDown(texts.dispose);

    final baselinePixels = await _shotTexts(texts, visibleFrames);
    expect(texts.memory.used, greaterThan(0));
    expect(reads, 144);
    expect(texts.debugKeptTextCount, 144);

    await _shotTexts(texts, _crowd(shift: const Offset(4, 2)));
    texts.memory.relieve(hidden: false);
    expect(texts.memory.used, greaterThan(0));
    expect(texts.debugKeptTextCount, 144);
    for (final frame in visibleFrames) {
      expect(texts.of(frame), isNotNull);
    }
    expect(reads, 144);

    visibleFrames = const [];
    await _shotTexts(texts, const []);
    texts.memory.relieve(hidden: false);
    expect(texts.memory.used, 0);
    expect(texts.debugKeptTextCount, 0);

    visibleFrames = _crowd();
    final reentryPixels = await _shotTexts(texts, visibleFrames);
    expect(reads, 288);
    expect(texts.debugKeptTextCount, 144);
    expect(reentryPixels, baselinePixels);
  }));

  testWidgets('CanvasScreen active text box and typed page editors survive memory pressure without state loss', (tester) async {
    await openCanvas(tester, settings: const DeviceSettings(penPopupShown: true));
    final textId = addText('Initial note', at: const Offset(180, 140), width: 260);
    addText('Offscreen note', at: const Offset(2200, 140), width: 240);
    final pageLayout = TextBoxLayout(
      '# Page note\n\nOriginal paragraph.',
      color: BrandTokens.light.ink,
      size: typedPageSize,
      width: 360,
      background: Colors.white,
      padding: typedPagePadding,
      minHeight: typedPageMinHeight,
    );
    final pageId = core.addTypedPage(
      name: 'Pinned page',
      text: '# Page note\n\nOriginal paragraph.',
      images: const [],
      rect: [520, 140, 360, pageLayout.box.height],
    )!;
    pageLayout.dispose();
    core.addTypedPage(
      name: 'Offscreen page',
      text: '# Away\n\nFar away page.',
      images: const [],
      rect: [2200, 420, 340, 220],
    );
    coreChanged(tester);
    await frames(tester);

    core.pan(dx: -2000, dy: 0);
    coreChanged(tester);
    await frames(tester);
    core.pan(dx: 2000, dy: 0);
    coreChanged(tester);
    await frames(tester);

    final texts = _presenterOf(tester).texts;
    expect(texts.debugKeptTextCount, 2);
    expect(texts.debugKeptPageCount, 2);

    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(220, 160));
    expect(field, findsOneWidget);
    expect(texts.typed, textId);
    await frames(tester, 10);
    const boxValue = TextEditingValue(
      text: 'Initial note draft',
      selection: TextSelection.collapsed(offset: 18),
      composing: TextRange(start: 13, end: 18),
    );
    tester.testTextInput.updateEditingValue(boxValue);
    await frames(tester);
    final boxEditable = tester.state<EditableTextState>(find.byType(EditableText));
    final boxFocus = tester.widget<TextField>(field).focusNode!;
    final boxController = tester.widget<TextField>(field).controller!;
    expect(boxFocus.hasFocus, isTrue);
    expect(boxController.value, boxValue);

    tester.binding.handleMemoryPressure();
    await frames(tester);
    expect(tester.takeException(), isNull);
    expect(texts.typed, textId);
    expect(texts.debugKeptTextCount, 1);
    expect(texts.debugKeptPageCount, 1);
    expect(tester.state<EditableTextState>(find.byType(EditableText)), same(boxEditable));
    expect(boxController.value, boxValue);
    expect(boxFocus.hasFocus, isTrue);

    await key(tester, LogicalKeyboardKey.keyZ, control: true);
    expect(boxController.text, 'Initial note');
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'Initial note draft',
      selection: TextSelection(baseOffset: 8, extentOffset: 12),
    ));
    await frames(tester);
    tester.binding.handleMemoryPressure();
    await frames(tester);
    expect(boxController.selection, const TextSelection(baseOffset: 8, extentOffset: 12));
    await key(tester, LogicalKeyboardKey.escape);
    expect(field, findsNothing);
    expect(core.textEmbed(id: textId)!.text, 'Initial note draft');

    core.pan(dx: -2000, dy: 0);
    coreChanged(tester);
    await frames(tester);
    core.pan(dx: 2000, dy: 0);
    coreChanged(tester);
    await frames(tester);
    expect(texts.debugKeptTextCount, 2);
    expect(texts.debugKeptPageCount, 2);

    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(580, 190));
    expect(field, findsOneWidget);
    expect(texts.typed, pageId);
    await frames(tester, 10);
    const pageValue = TextEditingValue(
      text: '# Page note\n\nEdited paragraph.',
      selection: TextSelection.collapsed(offset: 29),
      composing: TextRange(start: 20, end: 29),
    );
    tester.testTextInput.updateEditingValue(pageValue);
    await frames(tester);
    final pageEditable = tester.state<EditableTextState>(find.byType(EditableText));
    final pageFocus = tester.widget<TextField>(field).focusNode!;
    final pageController = tester.widget<TextField>(field).controller!;
    expect(pageFocus.hasFocus, isTrue);
    expect(pageController.value, pageValue);

    tester.binding.handleMemoryPressure();
    await frames(tester);
    expect(tester.takeException(), isNull);
    expect(texts.typed, pageId);
    expect(texts.debugKeptTextCount, 1);
    expect(texts.debugKeptPageCount, 1);
    expect(tester.state<EditableTextState>(find.byType(EditableText)), same(pageEditable));
    expect(pageController.value, pageValue);
    expect(pageFocus.hasFocus, isTrue);

    await key(tester, LogicalKeyboardKey.escape);
    expect(field, findsNothing);
    expect(core.typedPage(id: pageId)!.text, '# Page note\n\nEdited paragraph.');

    core.pan(dx: 0, dy: -2000);
    coreChanged(tester);
    await frames(tester);
    tester.binding.handleMemoryPressure();
    await frames(tester);
    expect(texts.debugKeptTextCount, 0);
    expect(texts.debugKeptPageCount, 0);
    expect(tester.takeException(), isNull);
  });
}
