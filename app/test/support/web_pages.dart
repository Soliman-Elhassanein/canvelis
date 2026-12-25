import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/helper_page.dart';
import 'package:canvelis/canvas/adapters/web_helper.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pump.dart';

class FakeWebHelper extends WebHelper {
  FakeWebHelper() : super(program: '', profile: '');

  final told = <(String, Map<String, Object?>)>[];
  late void Function(WebEvent event) hear;
  var opened = 0;
  var closed = false;

  @override
  int open(void Function(WebEvent event) hear, Map<String, Object?> page) {
    this.hear = hear;
    return ++opened;
  }

  @override
  void tell(int id, String what, [Map<String, Object?> values = const {}]) => told.add((what, values));

  @override
  void close(int id) => closed = true;
}

class FakePage extends HelperPage {
  FakePage(super.address, this.helper) : super(helper: helper);

  factory FakePage.at(String address) => FakePage(address, FakeWebHelper());

  final FakeWebHelper helper;

  Iterable<String> get told => helper.told.map((line) => line.$1);

  List<Map<String, Object?>> all(String what) => [for (final (name, values) in helper.told) if (name == what) values];

  bool get playing => !disposed && !_resting;

  bool get _resting => all('rest').lastOrNull?['on'] == true;

  void loaded() => helper.hear({'event': 'state', 'loading': false, 'back': false, 'forward': false});

  void moveTo(String address) => helper.hear({'event': 'address', 'url': address});

  var pictures = 0;

  @override
  Future<Uint8List?> systemPicture() {
    pictures++;
    return super.systemPicture();
  }

  Future<void> draw(WidgetTester tester, Color color) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(color, BlendMode.src);
    final drawn = recorder.endRecording();
    picture.value?.dispose();
    picture.value = await tester.runAsync(() => drawn.toImage(40, 30));
    drawn.dispose();
  }
}

const webPicture = Color(0xFF3366CC);

Future<Uint8List> webPicturePng(WidgetTester tester) async => (await tester.runAsync(() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(webPicture, BlendMode.src);
  final image = await recorder.endRecording().toImage(40, 30);
  return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}))!;

class WebCanvas {
  WebCanvas(this.tester, {this.uiScale = 1, this.size = const Size(1200, 800)});

  final WidgetTester tester;
  final double uiScale;
  final Size size;
  final pages = <FakePage>[];
  late final Uint8List _png;

  Size get viewport => size / uiScale;

  Future<void> show({Autosave? autosave, DeviceSettings settings = const DeviceSettings(), ThemeData? theme, bool paged = false,
      VoidCallback? onBack, RunRecords? records}) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    if (paged) {
      core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    } else {
      core.loadScene(seed: BigInt.zero, strokes: 0);
    }
    _png = await webPicturePng(tester);
    await tester.pumpWidget(MaterialApp(
      theme: theme ?? CanvelisTheme.light(),
      builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!),
      home: CanvasScreen(inkLayer: false, records: records, settings: settings, autosave: autosave, onBack: onBack, startPage: (address) {
        final page = FakePage.at(address);
        pages.add(page);
        return page;
      }),
    ));
    await tester.pump();
  }

  Future<int> pin(String site, Rect at) async {
    final rect = [at.left, at.top, at.width, at.height];
    final id = core.addWeb(name: site, address: 'https://$site/', rect: rect)!;
    expect(core.pinWeb(id: id, shown: rect, png: _png), isTrue);
    coreChanged(tester);
    await tester.pump();
    await tester.pump();
    return id;
  }

  int asset(int id) => core.listEmbeds().firstWhere((embed) => embed.id == id).assetId;

  var _tool = 'Pen';

  Future<void> tool(String name) async {
    if (name == _tool) return;
    await tester.tap(find.byTooltip(_tool = name));
    await tester.pump();
  }

  Offset on(Offset at) => at * uiScale;

  Future<TestGesture> down(Offset at, {PointerDeviceKind kind = PointerDeviceKind.mouse, int buttons = 1}) async {
    final gesture = await tester.startGesture(on(at), kind: kind, buttons: buttons);
    await tester.pump();
    return gesture;
  }

  Future<void> stroke(List<Offset> through, {PointerDeviceKind kind = PointerDeviceKind.mouse, int buttons = 1}) async {
    final gesture = await down(through.first, kind: kind, buttons: buttons);
    for (final at in through.skip(1)) {
      await gesture.moveTo(on(at));
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
    await tester.pump();
  }

  Future<void> press(Offset at, {PointerDeviceKind kind = PointerDeviceKind.mouse}) => stroke([at], kind: kind);

  Duration time = Duration.zero;

  Future<void> wheel(Offset at, {double by = 40, int after = 100}) async {
    time += Duration(milliseconds: after);
    await tester.sendEventToBinding(PointerScrollEvent(timeStamp: time, position: on(at), scrollDelta: Offset(0, by)));
    await tester.pump();
  }

  core.FrameOut get frame => core.frame(width: viewport.width, height: viewport.height, frameIntervalUs: BigInt.zero);

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4));
  }
}

final onLinux = TargetPlatformVariant.only(TargetPlatform.linux);
