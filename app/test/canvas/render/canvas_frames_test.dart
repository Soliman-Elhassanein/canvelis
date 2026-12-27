import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart';
import '../../support/web_pages.dart';

void main() {
  setUpAll(() => RustLib.init());

  late RunRecords records;
  setUp(() => records = RunRecords(recordFrameMemory: false));

  List<Object?> reasonsSince(int frames) => [
    for (final row in records.lines.where((row) => row['kind'] == 'frame').skip(frames)) ...row['reasons']! as List,
  ];

  bool busy(WidgetTester tester) {
    final painter = tester.widgetList<CustomPaint>(find.byType(CustomPaint)).map((paint) => paint.painter)
        .whereType<CanvasPainter>().single;
    final pictures = painter.presenter as FlutterPresenter;
    return (pictures.composer?.pending ?? false) ||
        (pictures.vello?.debugPending ?? 0) > 0 ||
        pictures.screenUpload.pending;
  }

  Future<int> still(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 3));
    for (var quiet = 0, seen = records.totalFrames; quiet < 10; quiet++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 50));
      if (records.totalFrames != seen || busy(tester)) quiet = 0;
      seen = records.totalFrames;
    }
    return records.totalFrames;
  }

  Future<Color> shownAt(WidgetTester tester, Offset at) async {
    final screen = tester.binding.renderViews.single.debugLayer! as OffsetLayer;
    final image = (await tester.runAsync(() => screen.toImage(at & const Size(1, 1))))!;
    final [red, green, blue, alpha] = (await tester.runAsync(image.toByteData))!.buffer.asUint8List();
    image.dispose();
    return Color.fromARGB(alpha, red, green, blue);
  }

  testWidgets('a page that plays shows each picture without redrawing the canvas, and tells the canvas when it fails', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(records: records);
    await canvas.pin('a.example', const Rect.fromLTWH(400, 200, 400, 300));
    await canvas.press(const Offset(600, 350));
    final page = canvas.pages.single..loaded();
    final before = await still(tester);
    for (var frame = 1; frame <= 20; frame++) {
      final color = Color.fromARGB(255, frame * 10, 0, 0);
      await page.draw(tester, color);
      page.moveTo('https://a.example/$frame');
      await tester.pump(const Duration(milliseconds: 16));
      expect(await shownAt(tester, const Offset(600, 350)), color);
    }
    expect(records.totalFrames, before, reason: '${reasonsSince(before)}');
    page.helper.hear({'event': 'failed'});
    await tester.pump();
    await tester.pump();
    expect(reasonsSince(before), contains('website'));
    await canvas.close();
  });

  testWidgets('ink written while a page plays is drawn in the same frame as the page', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show(records: records);
    await canvas.pin('a.example', const Rect.fromLTWH(400, 200, 400, 300));
    await canvas.press(const Offset(600, 350));
    final page = canvas.pages.single..loaded();
    await still(tester);
    final pen = await tester.startGesture(const Offset(100, 600), kind: PointerDeviceKind.stylus);
    await tester.pump(const Duration(milliseconds: 16));
    for (var frame = 1; frame <= 20; frame++) {
      final before = records.totalFrames;
      final color = Color.fromARGB(255, frame * 10, 0, 0);
      await page.draw(tester, color);
      await pen.moveTo(Offset(100.0 + frame * 10, 600), timeStamp: Duration(milliseconds: frame * 16));
      await tester.pump(const Duration(milliseconds: 16));
      expect(records.totalFrames, before + 1);
      expect(records.lines.lastWhere((row) => row['kind'] == 'frame')['last_x'], closeTo(100 + frame * 10, 0.01));
      expect(await shownAt(tester, const Offset(600, 350)), color);
    }
    await pen.up();
    await tester.pump();
    await canvas.close();
  });

  testWidgets('each typed word reaches the canvas, and a blinking caret does not', (tester) async {
    await openCanvas(tester, records: records);
    await key(tester, LogicalKeyboardKey.keyT);
    await press(tester, const Offset(300, 200));
    final before = await still(tester);
    await tester.pump(const Duration(seconds: 5));
    expect(records.totalFrames, before);
    tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: 'word', selection: TextSelection.collapsed(offset: 4)));
    await tester.pump();
    expect(reasonsSince(before), ['text']);
    await tester.pumpWidget(const SizedBox());
  });
}
