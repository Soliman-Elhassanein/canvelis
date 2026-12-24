import 'dart:async';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart' show PdfPress;
import 'package:canvelis/embeds/pdf_windows.dart';
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/embeds/pinned_in_use.dart';
import 'package:canvelis/embeds/web_tab.dart';
import 'package:canvelis/embeds/web_window.dart';
import 'package:canvelis/embeds/web_windows.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _view = Size(800, 600);

class _Page extends WebPage {
  _Page(super.address);

  final asked = <String>[];
  bool listening = false;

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

  @override
  Widget build(BuildContext context) {
    final frame = _frame();
    final websites = widget.inUse.websites;
    websites.follow(frame.floatingEmbeds, pinned: frame.pinned);
    return Stack(children: [
      Positioned.fill(child: Listener(behavior: HitTestBehavior.opaque, onPointerDown: (_) => outside++)),
      Positioned.fill(child: PinnedEmbeds(
        embeds: frame.pinned, inUse: widget.inUse, cornersOn: cornersOn, viewport: _view, pixelRatio: 1,
        accepts: (_) => true, controls: (child) => child,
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
    const engine = RustEngine();
    final images = EmbedImages(engine.imageAssetBytes);
    final key = GlobalKey();
    final controller = CanvasController(engine);
    void refresh() => (key.currentContext as Element?)?.markNeedsBuild();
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
      images: images,
      refresh: refresh,
    );
    final pdfs = PdfWindows(
      engine: engine, controller: controller, images: images, folder: () => null, refresh: refresh,
      press: (_) => PdfPress.ignore, cursor: () => MouseCursor.defer, pen: () => (color: 0, width: 1, highlighter: false),
      saveFailed: (_, _) {}, find: (_, _) {}, cannotSpeak: () {},
    );
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(),
        builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!), home: _Canvas(key: key, inUse = PinnedInUse(websites: windows, pdfs: pdfs), controller)));
    addTearDown(images.dispose);
    addTearDown(windows.dispose);
    addTearDown(pdfs.dispose);
  }

  int add(String site, {List<double> at = const [200, 100, 400, 300]}) =>
      core.addWeb(name: site, address: 'https://$site/', rect: at)!;

  Future<void> redraw(WidgetTester tester) async {
    windows.refresh();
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

  Future<void> finish(WidgetTester tester, {int? next}) => tester.runAsync(() async {
    for (var i = 0; i < 50 && windows.used != next; i++) {
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await tester.pump();
    await tester.pump();
  });

  testWidgets('pinning and floating again keeps the same page, and Use wakes it', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    final page = started.single;
    expect(page.asked, ['rest']);
    expect(find.text('Use'), findsOneWidget);
    await tester.tap(find.text('Use'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Done'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await finish(tester);
    expect(core.floatEmbed(id: id), isTrue);
    windows.open(id);
    await redraw(tester);
    expect(page.asked, ['rest', 'wake', 'rest', 'wake']);
    core.undo();
    windows.followHistory();
    await redraw(tester);
    core.redo();
    windows.followHistory();
    await redraw(tester);
    expect(page.asked, ['rest', 'wake', 'rest', 'wake', 'rest', 'wake']);
    expect(started, hasLength(1));
    expect(page.disposed, isFalse);
  });

  testWidgets('three pages sleep; the one used longest ago closes, keeps its card and loads again on Use', (tester) async {
    await show(tester);
    final first = await pinned(tester, 'a.example');
    for (final site in ['b.example', 'c.example']) {
      await pinned(tester, site);
    }
    expect(started.map((page) => page.disposed), [false, false, false]);
    await windows.use(first);
    await tester.pump();
    windows.leave();
    await finish(tester);
    await pinned(tester, 'd.example');
    expect(started.map((page) => page.disposed), [false, true, false, false], reason: 'b.example was used longest ago');
    await pinned(tester, 'e.example');
    await pinned(tester, 'f.example');
    expect(started.first.disposed, isTrue);
    expect(core.webAddress(id: first), 'https://a.example/');
    expect(core.listEmbeds().every((embed) => embed.assetId != 0), isTrue);
    await windows.use(first);
    await tester.pump();
    expect(started, hasLength(7));
    expect(started.last.address, 'https://a.example/');
  });

  testWidgets('only one website is in use, and leaving it keeps its place, new address and new picture', (tester) async {
    await show(tester);
    final left = await pinned(tester, 'a.example', at: const [0, 100, 350, 300]);
    final right = await pinned(tester, 'b.example', at: const [400, 100, 350, 300]);
    final place = _card(left).rect;
    await tester.tap(find.text('Use').first);
    await tester.pump();
    expect(windows.used, left);
    started.first.load('https://a.example/next', back: true);
    await tester.pump();
    await tester.tap(find.text('Use'));
    await finish(tester, next: right);
    expect(windows.used, right);
    expect(find.text('Done'), findsOneWidget);
    expect(started.first.asked.last, 'rest');
    expect(core.webAddress(id: left), 'https://a.example/next');
    expect(_card(left).rect, place);
    expect(_card(left).assetId, isNot(_card(right).assetId), reason: 'a fresh picture took the place of the old one');
    core.undo();
    expect(core.webAddress(id: left), 'https://a.example/', reason: 'the picture and its address go back together');
    core.redo();
    expect(core.webAddress(id: left), 'https://a.example/next');
  });

  testWidgets('Back at rest first puts the page in use, and buttons that cannot work are off', (tester) async {
    await show(tester);
    await pinned(tester, 'a.example');
    IconButton button(IconData icon) => tester.widget(find.ancestor(of: find.byIcon(icon), matching: find.byType(IconButton)));
    expect(button(Icons.arrow_back).onPressed, isNull);
    expect(button(Icons.arrow_forward).onPressed, isNull);
    await windows.use(core.listEmbeds().single.id);
    await tester.pump();
    started.single.load('https://a.example/next', back: true);
    windows.leave();
    await finish(tester);
    started.single.asked.clear();
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pump();
    await tester.pump();
    expect(started.single.asked, ['wake', 'back']);
    expect(windows.used, isNotNull);
  });

  testWidgets('a page that may be listening is closed, not kept', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    await windows.use(id);
    started.single.listening = true;
    windows.leave();
    await finish(tester);
    expect(started.single.disposed, isTrue);
    expect(core.webAddress(id: id), 'https://a.example/');
  });

  testWidgets('deleting a website closes its page, and undoing that loads it on Use', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    expect(core.deleteEmbed(id: id), isTrue);
    await redraw(tester);
    expect(started.single.disposed, isTrue);
    core.undo();
    windows.followHistory();
    await redraw(tester);
    expect(started, hasLength(1));
    await tester.tap(find.text('Use'));
    await tester.pump();
    await tester.pump();
    expect(started, hasLength(2));
  });

  testWidgets('undo while a page goes to rest keeps the redo step', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    core.addWeb(name: 'later', address: 'https://later.example/', rect: [0, 0, 340, 200]);
    await windows.use(id);
    await tester.pump();
    windows.leave();
    core.undo();
    windows.followHistory();
    await finish(tester);
    expect(core.listEmbeds(), hasLength(1));
    core.redo();
    expect(core.listEmbeds(), hasLength(2));
  });

  testWidgets('the bar goes when it is too small to press or would fill the screen', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example');
    Rect? barAt(double zoom) {
      core.zoomAt(x: 400, y: 300, factor: zoom / _card(id).pageZoom);
      return _card(id).bar(_view);
    }
    expect(barAt(1)!.height, closeTo(49, 1e-3));
    expect(barAt(1)!.bottom, closeTo(_card(id).pictureRect.top, 1e-3));
    expect(barAt(.5)!.height, closeTo(24.5, 1e-3));
    expect(barAt(.48), isNull);
    expect(barAt(4)!.height, closeTo(196, 1e-3));
    expect(barAt(8), isNull);
    barAt(1);
    await redraw(tester);
    expect(find.byType(WebBar), findsOneWidget);
    barAt(.4);
    await redraw(tester);
    expect(find.byType(WebBar), findsNothing);
  });

  testWidgets('a bar takes presses only where nothing lies over it, and hands the wheel to the canvas', (tester) async {
    await show(tester);
    await pinned(tester, 'a.example', at: const [100, 100, 400, 300]);
    await pinned(tester, 'b.example', at: const [300, 80, 400, 300]);
    final canvas = tester.state<_CanvasState>(find.byType(_Canvas));
    await tester.tapAt(const Offset(140, 330));
    expect(canvas.outside, 1, reason: 'the picture lets the pen through');
    await tester.tapAt(const Offset(460, 135));
    await tester.pump();
    expect(windows.used, isNull, reason: 'the Use button of the lower card is covered');
    await tester.sendEventToBinding(const PointerScrollEvent(position: Offset(230, 120), scrollDelta: Offset(0, 20)));
    expect(canvas.wheel, const Offset(230, 120));
  });

  testWidgets('two fingers on a touchpad reach the canvas from a resting bar, never from a website in use', (tester) async {
    await show(tester);
    await pinned(tester, 'a.example', at: const [100, 100, 400, 300]);
    final canvas = tester.state<_CanvasState>(find.byType(_Canvas));
    Future<void> swipe(Offset at) async {
      final pad = TestPointer(7, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pad.panZoomStart(at));
      await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -30)));
      await tester.sendEventToBinding(pad.panZoomEnd());
      await tester.pump();
    }
    await swipe(const Offset(230, 120));
    expect(canvas.touchpad.map((event) => event.runtimeType.toString()), hasLength(3));
    expect(canvas.touchpad.first.localPosition, const Offset(230, 120));
    canvas.touchpad.clear();
    await tester.tap(find.text('Use'));
    await tester.pump();
    await tester.pump();
    for (final at in const [Offset(230, 120), Offset(300, 300)]) {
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
    await tester.tap(find.text('Use'));
    await tester.pump();
    await tester.pump();
    await tester.drag(find.byKey(ValueKey('pinned-resize-$id')), const Offset(60, 80), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(_card(id).pageWidth, closeTo(460, .01));
    expect(_card(id).pictureRect, rectMoreOrLessEquals(const Rect.fromLTWH(250, 99, 460, 331), epsilon: .01));
    expect(tester.getSize(find.byType(WebWindow)), within(distance: .01, from: const Size(460, 380)));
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
    await tester.tap(find.text('Done'));
    await finish(tester);
    expect(_card(id).assetId, isNot(before.assetId));
    core.undo();
    expect(_card(id).pictureRect, rectMoreOrLessEquals(before.pictureRect, epsilon: .01));
    expect((_card(id).assetId, _card(id).pageWidth), (before.assetId, before.pageWidth));
    core.redo();
    expect(_card(id).pictureRect, rectMoreOrLessEquals(last.pictureRect, epsilon: .01));
  });

  testWidgets('the corners of a pinned website keep to the pointer when the UI is scaled', (tester) async {
    await show(tester, uiScale: 0.75);
    final id = await pinned(tester, 'a.example', at: const [250, 50, 400, 300]);
    await tester.tap(find.text('Use'));
    await tester.pump();
    await tester.pump();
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

  testWidgets('leaving during a corner drag waits for its end and pictures the last size', (tester) async {
    await show(tester);
    final id = await pinned(tester, 'a.example', at: const [200, 50, 400, 300]);
    await tester.tap(find.text('Use'));
    await tester.pump();
    await tester.pump();
    final corner = await tester.startGesture(tester.getCenter(find.byKey(ValueKey('pinned-resize-$id'))));
    await corner.moveBy(const Offset(40, 0));
    await tester.pump();
    unawaited(inUse.leave());
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
    expect(inUse.id, id);
    await corner.moveBy(const Offset(100, 0));
    await tester.pump();
    await corner.up();
    await finish(tester);
    expect(inUse.id, isNull);
    expect(_card(id).pageWidth, closeTo(540, .01));
    final picture = await tester.runAsync(() async =>
        (await (await ui.instantiateImageCodec(core.imageAssetBytes(assetId: _card(id).assetId)!)).getNextFrame()).image);
    expect(picture!.width / picture.height, closeTo(540 / 251, .02));
    await inUse.use(_card(id));
    await tester.pump();
    unawaited(inUse.leave());
    await tester.pump();
    await tester.drag(find.byKey(ValueKey('pinned-resize-$id')), const Offset(-50, 0), kind: PointerDeviceKind.mouse);
    await finish(tester);
    expect(_card(id).pageWidth, closeTo(540, .01), reason: 'no drag starts while the picture is taken');
  });

  testWidgets('a website and a PDF are never in use together', (tester) async {
    await show(tester);
    final web = await pinned(tester, 'a.example', at: const [0, 100, 350, 300]);
    final pdf = core.addPdf(name: 'b', original: false, link: 'b.pdf', pages: [(0, 1)], rect: [400, 100, 350, 300])!;
    expect(core.pinEmbed(id: pdf, shown: [400, 100, 350, 300]), isTrue);
    await redraw(tester);
    await tester.tap(find.text('Use').first);
    await tester.pump();
    await tester.pump();
    expect(inUse.id, web);
    started.single.load('https://a.example/next');
    await tester.pump();
    await tester.tap(find.text('Use'));
    await finish(tester);
    expect(inUse.id, pdf);
    expect(find.text('Done'), findsOneWidget);
    expect(core.webAddress(id: web), 'https://a.example/next', reason: 'the website kept its last page');
    unawaited(inUse.use(_card(web)));
    unawaited(inUse.use(_card(pdf)));
    await finish(tester);
    expect((windows.used, inUse.id), (null, pdf), reason: 'the last one asked for wins');
    await inUse.leave();
    await tester.pump();
    expect(inUse.id, isNull);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('on a phone the zoom gauge makes room for a website in use', (tester) async {
    tester.view
      ..physicalSize = const Size(375, 760)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(),
        home: const CanvasScreen(inkLayer: false, settings: DeviceSettings())));
    await tester.pump();
    final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: [0, 100, 300, 400])!;
    expect(core.pinWeb(id: id, shown: [0, 100, 300, 400], png: png), isTrue);
    await tester.pump();
    expect(find.byType(DepthGauge), findsOneWidget);
    await tester.tap(find.text('Use'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(DepthGauge), findsNothing);
    await tester.tap(find.text('Done'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(DepthGauge), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a double press uses the page with Select or Hand but draws with the pen, and Esc leaves', (tester) async {
    tester.view
      ..physicalSize = const Size(1200, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(),
        home: const CanvasScreen(inkLayer: false, settings: DeviceSettings())));
    await tester.pump();
    final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: [400, 100, 400, 300])!;
    expect(core.pinWeb(id: id, shown: [400, 100, 400, 300], png: png), isTrue);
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
      await tester.tap(find.byTooltip(tool));
      await tester.pump();
      time += const Duration(seconds: 1);
      await press(const Offset(600, 300));
      await press(const Offset(450, 200));
      expect(find.text('Done'), findsNothing, reason: 'two presses apart are not a double press');
      await twice();
      expect(find.text('Done'), findsOneWidget, reason: tool);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump();
      expect(find.text('Done'), findsNothing);
    }
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
