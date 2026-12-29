import 'dart:async';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/embeds/live_pages.dart';
import 'package:canvelis/embeds/page_presses.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart' show PdfPress;
import 'package:canvelis/embeds/pdf_windows.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/embeds/pinned_in_use.dart';
import 'package:canvelis/embeds/web_tab.dart';
import 'package:canvelis/embeds/web_window.dart';
import 'package:canvelis/embeds/web_windows.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/frames.dart';
import '../support/pills.dart';
import '../support/pump.dart';

const _view = Size(800, 600);

class _Page extends WebPage {
  _Page(super.address);

  final asked = <String>[];
  bool listening = false;
  final captures = <Completer<Uint8List>>[];
  bool block = false;

  @override
  Future<Uint8List?> systemPicture() {
    if (!block) return super.systemPicture();
    final capture = Completer<Uint8List>();
    captures.add(capture);
    return capture.future;
  }

  void disconnect() => super.fail(WebTrouble.unreachable);

  void load(String address, {bool back = false}) {
    started();
    follow(address: address, loading: false, canGoBack: back);
  }

  @override
  void go(String address) => load(address);
  @override
  void back() => asked.add('back');
  @override
  void forward() => asked.add('forward');
  @override
  void reload() => asked.add('reload');
  @override
  void stop() => asked.add('stop');
  @override
  void show(bool visible) {}
  @override
  void rest() => asked.add('rest');
  @override
  void wake() => asked.add('wake');
  @override
  bool mayListen({required bool allowed}) => listening;
}

class _Sites implements MicrophoneSites {
  @override
  bool allows(String origin) => false;
  @override
  void set(String origin, {required bool allowed}) {}
}

class _Canvas extends StatefulWidget {
  const _Canvas(this.inUse, this.controller, {super.key});

  final PinnedInUse inUse;
  final CanvasController controller;

  @override
  State<_Canvas> createState() => _CanvasState();
}

class _CanvasState extends State<_Canvas> {
  var outside = 0;
  Offset? wheel;
  final touchpad = <PointerEvent>[];
  int? cornersOn;
  late final presses = PagePresses(
    pageAt: (at) {
      final top = _frame().pinned.where((embed) => embed.card.contains(at)).lastOrNull;
      return top != null && top.pictureRect.contains(at) ? top : null;
    },
    accepts: (_) => true,
    inUse: widget.inUse,
  );

  @override
  Widget build(BuildContext context) {
    final frame = _frame();
    final websites = widget.inUse.websites;
    websites.follow(frame.floatingEmbeds, pinned: frame.pinned);
    widget.inUse.pdfs.follow(frame.floatingEmbeds, pinned: {for (final e in frame.pinned) if (e.pdf) e.id});
    widget.inUse.follow(frame.pinned);
    return Stack(children: [
      Positioned.fill(child: Listener(behavior: HitTestBehavior.opaque, onPointerDown: (event) {
        if (!presses.owns(event)) outside++;
      })),
      Positioned.fill(child: LivePages(embeds: frame.pinned, inUse: widget.inUse, presses: presses, presenter: null,
          viewport: _view, pixelRatio: 1)),
      Positioned.fill(child: PinnedEmbeds(
        embeds: frame.pinned, inUse: widget.inUse, presses: presses, openPill: cornersOn, viewport: _view,
        togglePill: (embed) => setState(() => cornersOn = cornersOn == embed.id ? null : embed.id),
        pill: (embed, drag, tools, top) => EmbedPill(
          id: embed.id, title: _title(embed.id, embed.name), rect: embed.pictureRect, area: Offset.zero & _view,
          open: cornersOn == embed.id, toggle: () => setState(() => cornersOn = cornersOn == embed.id ? null : embed.id),
          drag: drag, pin: (pinned: true, press: () {}), actions: (_) => [], pen: (_) {}, tools: tools, kind: embed.kind,
        ),
        accepts: (_) => true, controls: (child) => child,
        onCorner: (_, _) => false,
        onResize: (embed, rect, {required width, required commit}) {
          widget.controller.resizePinned(embed.id, [rect.left, rect.top, rect.width, rect.height], width: width, commit: commit);
          setState(() {});
        },
        titleOf: _title,
        onSignal: (event) => wheel = event.localPosition,
        onTouchpad: touchpad.add,
      )),
      for (final embed in frame.floatingEmbeds)
        Positioned(width: 400, height: 300, child: websites.window(embed.id, _title(embed.id, embed.name), 1)),
    ]);
  }
}

EmbedTitle _title(int id, String name) =>
    EmbedTitle(name: name, onRename: (next) => core.renameEmbed(id: id, name: next));

core.FrameOut _frame() => core.frame(width: _view.width, height: _view.height, frameIntervalUs: BigInt.zero);

core.EmbedFrame _card(int id) => _frame().pinned.firstWhere((embed) => embed.id == id);

void main() {
  late Uint8List png;
  late List<_Page> started;
  late WebWindows windows;
  late PinnedInUse inUse;

  setUpAll(() async {
    await RustLib.init();
    TestWidgetsFlutterBinding.ensureInitialized();
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const Color(0xFF112233), BlendMode.src);
    final image = await recorder.endRecording().toImage(400, 251);
    png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  });

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    _frame();
    started = [];
  });

  Future<void> show(WidgetTester tester, {double uiScale = 1}) async {
    tester.view
      ..physicalSize = _view
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final engine = RustEngine();
    final images = EmbedImages(engine.imageAssetBytes);
    final key = GlobalKey();
    final controller = CanvasController(engine);
    final frames = Frames(() => (key.currentContext as Element?)?.markNeedsBuild());
    windows = WebWindows(
      engine: engine,
      controller: controller,
      start: (address) {
        final page = _Page(address);
        started.add(page);
        return page;
      },
      sites: _Sites(),
      accepts: (_) => true,
      frames: frames,
    );
    final pdfs = PdfWindows(
      engine: engine, controller: controller, images: images, folder: () => null, frames: frames,
      press: (_, _) => PdfPress.ignore, cursor: (_) => MouseCursor.defer, pen: (_) => (color: 0, width: 1, highlighter: false),
      tool: (_) => PdfTool.select, chooseTool: (_, _) {}, saveFailed: (_, _) {}, find: (_, _) {}, cannotSpeak: () {},
    );
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(),
        builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!), home: _Canvas(key: key, inUse = PinnedInUse(websites: windows, pdfs: pdfs, focusCanvas: () {}), controller)));
    addTearDown(images.dispose);
    addTearDown(windows.dispose);
    addTearDown(pdfs.dispose);
  }

  int add(String site, {List<double> at = const [200, 100, 400, 300]}) =>
      core.addWeb(name: site, address: 'https://$site/', rect: at)!;

  Future<void> redraw(WidgetTester tester) async {
    windows.frames.changed(FrameReason.website);
    await tester.pump();
    await tester.pump();
  }

  Future<int> pinned(WidgetTester tester, String site, {List<double> at = const [200, 100, 400, 300]}) async {
    final id = add(site, at: at);
    await redraw(tester);
    windows.open(id);
    await tester.pump();
    started.last.load('https://$site/');
    expect(core.pinWeb(id: id, shown: at, png: png), isTrue);
    await redraw(tester);
    return id;
  }

  Future<void> until(WidgetTester tester, bool Function() done, String what) => pumpUntil(tester, done, waitingFor: what);

  Future<void> pressPage(WidgetTester tester, int id) async {
    await tester.tapAt(_card(id).pictureRect.center);
    await tester.pump();
    await tester.pump();
  }

  testWidgets('area copy refuses a stale website only when its picture is in the crop', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    final card = _card(id);
    started.single.disconnect();
    expect(await windows.areaPictures([card], const Rect.fromLTWH(0, 0, 5, 5)), isEmpty);
    await expectLater(windows.areaPictures([card], card.pictureRect), throwsStateError);
  });

  testWidgets('pinning and floating again keeps the same page running, also through undo and redo', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    final page = started.single;
    expect(find.text('Use'), findsNothing);
    await pressPage(tester, id);
    expect(find.text('Done'), findsNothing);
    inUse.release();
    await redraw(tester);
    expect(core.floatEmbed(id: id), isTrue);
    await redraw(tester);
    for (final step in [core.undo, core.redo]) {
      step();
      windows.followHistory();
      await redraw(tester);
    }
    expect(page.asked, isEmpty, reason: 'it never rested');
    expect(started, hasLength(1));
    expect(page.disposed, isFalse);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('beyond three live and three resting pages the one used longest ago closes, keeps its card and loads again on a press', (tester) async {
    await show(tester);
    final ids = [for (var i = 0; i < 6; i++) await pinned(tester, '$i.example')];
    await until(tester, () => started.where((page) => page.asked.contains('rest')).length == 3, 'three pages at rest');
    expect(started.map((page) => page.asked.contains('rest')), [true, true, true, false, false, false]);
    expect(started.any((page) => page.disposed), isFalse);
    await pinned(tester, '6.example');
    await until(tester, () => started.first.disposed, 'the first page to close');
    expect(started.where((page) => page.disposed), hasLength(1));
    expect(core.webAddress(id: ids.first), 'https://0.example/');
    expect(core.listEmbeds().every((embed) => embed.assetId != 0), isTrue);
    inUse.use(_card(ids.first));
    await tester.pump();
    expect(started, hasLength(8));
    expect(started.last.address, 'https://0.example/');
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('one website has the keyboard, and leaving it keeps its place, new address and old picture, which closing renews', (tester) async {
    await show(tester);
    final left = await pinned(tester, 'a.example', at: const [0, 100, 350, 300]);
    final right = await pinned(tester, 'b.example', at: const [400, 100, 350, 300]);
    final before = _card(left);
    await pressPage(tester, left);
    expect(windows.used, left);
    started.first.load('https://a.example/next', back: true);
    await tester.pump();
    await pressPage(tester, right);
    expect(windows.used, right);
    expect((core.webAddress(id: left), _card(left).assetId), ('https://a.example/next', before.assetId));
    unawaited(windows.renewPictures());
    await until(tester, () => _card(left).assetId != before.assetId, 'the new picture');
    expect(started.first.asked, isEmpty, reason: 'it stays live');
    expect(core.webAddress(id: left), 'https://a.example/next');
    expect(_card(left).rect, before.rect);
    core.undo();
    expect(core.webAddress(id: left), 'https://a.example/next', reason: 'the new picture was no undo step');
  });

  testWidgets('Back at rest first wakes the page, and buttons that cannot work are off', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    await openPill(tester, id);
    IconButton button(IconData icon) => tester.widget(find.ancestor(of: find.byIcon(icon), matching: find.byType(IconButton)));
    expect(button(Icons.arrow_back).onPressed, isNull);
    await openSettings(tester, id);
    expect(button(Icons.arrow_forward).onPressed, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settlePill(tester);
    started.single.load('https://a.example/next', back: true);
    windows.tab(id).rest();
    await redraw(tester);
    started.single.asked.clear();
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pump();
    expect(started.single.asked, ['wake', 'back']);
    expect(windows.used, id);
  });

  testWidgets('save limits pictures, export waits its turn and microphone release bypasses both', (tester) async {
    await show(tester);
    final ids = [for (var i = 0; i < 3; i++) await pinned(tester, '$i.example')];
    windows.use(ids.last);
    await tester.pump();
    for (final page in started) {
      page.block = true;
    }
    final save = windows.renewPictures();
    await tester.pump();
    expect(started.map((page) => page.captures.length), [1, 1, 0]);
    final card = _card(ids.first);
    final export = windows.areaPictures([card], card.pictureRect);
    started.last.listening = true;
    windows.release();
    expect(started.last.captures, hasLength(1));
    await tester.pump(const Duration(milliseconds: 501));
    await tester.pump();
    expect(started.last.disposed, isTrue);
    started.last.captures.single.complete(png);
    started.first.captures.first.complete(png);
    await tester.pump();
    expect(started.first.captures, hasLength(2));
    started.first.captures.last.complete(png);
    started[1].captures.single.complete(png);
    await save;
    expect((await export)[card.assetId], png);
    expect(started.last.captures, hasLength(1));
  });

  testWidgets('an export cannot return pixels from a replaced website', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    final card = _card(id);
    final page = started.single..block = true;
    final result = expectLater(windows.areaPictures([card], card.pictureRect), throwsStateError);
    await tester.pump();
    windows.tab(id)
      ..close()
      ..open();
    page.captures.single.complete(png);
    await result;
    await tester.pump();
  });

  testWidgets('a late microphone picture cannot close a reactivated tab', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    windows.use(id);
    await tester.pump();
    final page = started.single
      ..block = true
      ..listening = true;
    windows.release();
    windows.use(id);
    page.captures.single.complete(png);
    await tester.pump();
    expect(windows.tab(id).page, same(page));
    expect(windows.used, id);
    expect(page.disposed, isFalse);
    page.listening = false;
  });

  testWidgets('a page that may be listening is closed, not kept', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    await pressPage(tester, id);
    started.single.listening = true;
    inUse.release();
    await until(tester, () => started.single.disposed, 'the page to close');
    expect(core.webAddress(id: id), 'https://a.example/');
  });

  testWidgets('deleting a website closes its page, and undoing that loads it on a press', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    expect(core.deleteEmbed(id: id), isTrue);
    await redraw(tester);
    expect(started.single.disposed, isTrue);
    core.undo();
    windows.followHistory();
    await redraw(tester);
    expect(started, hasLength(1));
    await pressPage(tester, id);
    expect(started, hasLength(2));
  });

  testWidgets('undo while a page gets its new picture keeps the redo step', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example', at: const [200, 250, 400, 300]);
    final before = _card(id).assetId;
    core.addWeb(name: 'later', address: 'https://later.example/', rect: [0, 0, 340, 200]);
    await pressPage(tester, id);
    inUse.release();
    unawaited(windows.renewPictures());
    core.undo();
    windows.followHistory();
    await until(tester, () => _card(id).assetId != before, 'the new picture');
    expect(core.listEmbeds(), hasLength(1));
    core.redo();
    expect(core.listEmbeds(), hasLength(2));
  });

  testWidgets('the bar hides only when the picture is too small', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    for (final zoom in [1.0, .5, .1, 4.0, 8.0]) {
      core.zoomAt(x: 400, y: 300, factor: zoom / _card(id).pageZoom);
      await redraw(tester);
      await settlePill(tester);
      if (zoom == .1) {
        expect(faceOf(id), findsNothing);
      } else {
        expect(tester.getSize(faceOf(id)).height, 5);
      }
    }
  });

  testWidgets('a bar takes presses only where nothing lies over it, and hands the wheel to the canvas', (tester) async {
    await show(tester);
    final low = await pinned(tester, 'a.example', at: const [100, 100, 400, 300]);
    final high = await pinned(tester, 'b.example', at: const [300, 80, 400, 300]);
    final canvas = tester.state<_CanvasState>(find.byType(_Canvas));
    await tester.tapAt(const Offset(140, 330));
    expect((canvas.outside, windows.used), (0, low));
    await tester.tapAt(const Offset(460, 135));
    await tester.pump();
    expect(windows.used, high, reason: 'the bar of the lower card is covered');
    await tester.sendEventToBinding(const PointerScrollEvent(position: Offset(280, 120), scrollDelta: Offset(0, 20)));
    expect(canvas.wheel, const Offset(280, 120));
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('two fingers on a touchpad reach the canvas from a resting bar, never from a website with the keyboard', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example', at: const [100, 100, 400, 300]);
    final canvas = tester.state<_CanvasState>(find.byType(_Canvas));
    Future<void> swipe(Offset at) async {
      final pad = TestPointer(7, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pad.panZoomStart(at));
      await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -30)));
      await tester.sendEventToBinding(pad.panZoomEnd());
      await tester.pump();
    }
    await swipe(const Offset(280, 120));
    expect(canvas.touchpad.map((event) => event.runtimeType.toString()), hasLength(3));
    expect(canvas.touchpad.first.localPosition, const Offset(280, 120));
    canvas.touchpad.clear();
    await pressPage(tester, id);
    for (final at in const [Offset(280, 120), Offset(300, 300)]) {
      await swipe(at);
      await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: const Offset(0, 20)));
    }
    expect(canvas.touchpad, isEmpty);
    expect(canvas.wheel, isNull);
  });

  testWidgets('a website in use changes size from its corners, and one undo brings back the old size and picture', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example', at: const [250, 50, 400, 300]);
    final before = _card(id);
    await pressPage(tester, id);
    await openPill(tester, id);
    await tester.drag(find.byKey(ValueKey('pinned-resize-$id')), const Offset(60, 80), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(_card(id).pageWidth, closeTo(460, .01));
    expect(_card(id).pictureRect, rectMoreOrLessEquals(const Rect.fromLTWH(250, 99, 460, 331), epsilon: .01));
    expect(tester.getSize(find.byType(WebPageArea)), within(distance: .01, from: const Size(460, 331)));
    await tester.drag(find.byKey(ValueKey('pinned-resize-$id')), const Offset(-600, -600), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(_card(id).pictureRect.size, within(distance: .01, from: const Size(340, 151)), reason: 'as small as a floating window');
    await tester.drag(find.byKey(ValueKey('pinned-scale-$id')), const Offset(-68, 0), kind: PointerDeviceKind.mouse);
    await tester.pump();
    final last = _card(id);
    expect(last.pageWidth, closeTo(340, .01));
    expect(last.pictureRect.right, closeTo(590, .01));
    expect(last.pageZoom, greaterThan(1.1));
    expect(windows.used, id);
    inUse.release();
    unawaited(windows.renewPictures());
    await until(tester, () => _card(id).assetId != before.assetId, 'the new picture');
    core.undo();
    expect(_card(id).pictureRect, rectMoreOrLessEquals(before.pictureRect, epsilon: .01));
    expect((_card(id).assetId, _card(id).pageWidth), (before.assetId, before.pageWidth));
    core.redo();
    expect(_card(id).pictureRect, rectMoreOrLessEquals(last.pictureRect, epsilon: .01));
  });

  testWidgets('the corners of a pinned website keep to the pointer when the UI is scaled', (tester) async {
    await show(tester, uiScale: 0.75);
    final id = await pinned(tester, 'a.example', at: const [250, 50, 400, 300]);
    await pressPage(tester, id);
    await openPill(tester, id);
    for (final corner in const ['resize', 'scale']) {
      final picture = _card(id).pictureRect;
      final by = corner == 'resize' ? const Offset(60, 45) : Offset(-40, 40 * picture.height / picture.width);
      final mark = find.byKey(ValueKey('pinned-$corner-$id'));
      final from = tester.getCenter(mark);
      await tester.drag(mark, by, kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(tester.getCenter(mark) - from, within(distance: 0.5, from: by), reason: corner);
    }
  });

  testWidgets('closing during a corner drag waits for its end and pictures the last size', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example', at: const [200, 50, 400, 300]);
    await pressPage(tester, id);
    await openPill(tester, id);
    final corner = await tester.startGesture(tester.getCenter(find.byKey(ValueKey('pinned-resize-$id'))));
    await corner.moveBy(const Offset(40, 0));
    await tester.pump();
    final before = _card(id).assetId;
    inUse.release();
    unawaited(windows.renewPictures());
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
    expect(_card(id).assetId, before);
    await corner.moveBy(const Offset(100, 0));
    await tester.pump();
    await corner.up();
    await until(tester, () => _card(id).assetId != before, 'the new picture');
    expect(_card(id).pageWidth, closeTo(540, .01));
    final picture = await tester.runAsync(() async =>
        (await (await ui.instantiateImageCodec(core.imageAssetBytes(assetId: _card(id).assetId)!)).getNextFrame()).image);
    expect(picture!.width / picture.height, closeTo(540 / 251, .02));
  });

  testWidgets('a website and a PDF are in use together, and one of them has the keyboard', (tester) async {
    await show(tester);
    final web = await pinned(tester, 'a.example', at: const [0, 100, 350, 300]);
    final pdf = core.addPdf(name: 'b', original: false, link: 'b.pdf', pages: [(0, 1)], rect: [400, 100, 350, 300])!;
    expect(core.pinEmbed(id: pdf, shown: [400, 100, 350, 300]), isTrue);
    await redraw(tester);
    await pressPage(tester, web);
    expect(inUse.id, web);
    await pressPage(tester, pdf);
    expect(inUse.id, pdf);
    await pressPage(tester, web);
    expect(inUse.id, web);
    await pressPage(tester, pdf);
    expect(inUse.id, pdf);
    expect(inUse.pdfs.readingOf(pdf), isNotNull);
    expect(started.single.asked, isEmpty);
    inUse.release();
    await redraw(tester);
    expect(inUse.id, isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a single press focuses a pinned PDF with Select or Hand', (tester) async {
    tester.view
      ..physicalSize = const Size(1200, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(),
        home: const CanvasScreen(inkLayer: false, settings: DeviceSettings())));
    await tester.pump();
    final id = core.addPdf(name: 'b', original: false, link: 'b.pdf', pages: [(0, 1)], rect: [400, 100, 400, 300])!;
    expect(core.pinEmbed(id: id, shown: [400, 100, 400, 300]), isTrue);
    await tester.pump();
    var time = Duration.zero;
    Future<void> press(Offset at) async {
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      time += const Duration(milliseconds: 90);
      await tester.sendEventToBinding(mouse.down(at, timeStamp: time));
      time += const Duration(milliseconds: 30);
      await tester.sendEventToBinding(mouse.up(timeStamp: time));
      await tester.pump(const Duration(milliseconds: 120));
    }
    Future<void> twice() async {
      time += const Duration(seconds: 1);
      await press(const Offset(600, 300));
      await press(const Offset(600, 300));
      await tester.pump();
    }
    core.setTool(tool: core.Tool.draw);
    await twice();
    expect(find.text('Done'), findsNothing);
    for (final tool in ['Select', 'Hand']) {
      await press(const Offset(950, 490));
      await tester.tap(find.byTooltip(tool));
      await tester.pump();
      final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
      expect(pdfs.focused, isNull, reason: 'Before the first $tool press');
      time += const Duration(seconds: 1);
      await press(const Offset(600, 300));
      expect(pdfs.focused, id, reason: 'After the first $tool press');
      await press(const Offset(450, 200));
      await openPill(tester, id);
      expect(find.text('Use'), findsNothing);
      await tester.tap(gripOf(id));
      await settlePill(tester);
      await twice();
      await openPill(tester, id);
      expect(pdfs.focused, id, reason: tool);
      expect(find.text('Done'), findsNothing);
      await tester.tap(gripOf(id));
      await settlePill(tester);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
