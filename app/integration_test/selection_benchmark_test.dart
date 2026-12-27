import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  testWidgets('selecting 10000 of 100000 strokes stays within budget', (tester) async {
    const w = 1440.0, h = 900.0;
    final interval = BigInt.from(16_667);
    final pictures = FlutterPresenter();
    core.loadScene(seed: BigInt.zero, strokes: 100000);
    core.setTool(tool: core.Tool.select);
    core.setSelectMode(mode: core.SelectMode.rectangle);
    int us(void Function() run) {
      final watch = Stopwatch()..start();
      run();
      return watch.elapsedMicroseconds;
    }
    void frame() {
      final out = core.frame(width: w, height: h, frameIntervalUs: interval);
      pictures.update(out);
      final recorder = ui.PictureRecorder();
      pictures.paint(ui.Canvas(recorder), out);
      recorder.endRecording().dispose();
    }

    frame();
    const l = w / 2 - 126, t = h / 2 - 126, r = w / 2 + 126, b = h / 2 + 126;
    core.pointerDown(id: BigInt.one, x: l, y: t, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: r, y: b, tUs: BigInt.from(4000));
    final box = us(() {
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000));
      frame();
    });
    final count = core.selectionCount();
    expect(count, inInclusiveRange(8000, 12000));

    List<int> drag(double x0, double y0, double Function(int) dx, double Function(int) dy, {core.Corner? corner}) {
      final times = <int>[];
      corner == null
          ? core.pointerDown(id: BigInt.two, x: x0, y: y0, tUs: BigInt.zero)
          : core.startPull(id: BigInt.two, x: x0, y: y0, corner: corner);
      for (var i = 1; i <= 60; i++) {
        times.add(us(() {
          core.pointerMove(id: BigInt.two, x: x0 + dx(i), y: y0 + dy(i), tUs: BigInt.from(i * 16_667));
          frame();
        }));
      }
      times.add(us(() {
        core.pointerUp(id: BigInt.two, tUs: BigInt.from(61 * 16_667));
        frame();
      }));
      return times;
    }

    final move = drag(w / 2, h / 2, (i) => i * 2.0, (i) => i.toDouble());
    var bounds = core.frame(width: w, height: h, frameIntervalUs: interval).selection!.bounds;
    final resize = drag(bounds[0], bounds[3], (i) => -i * 1.0, (i) => i * 1.0, corner: core.Corner.size);
    bounds = core.frame(width: w, height: h, frameIntervalUs: interval).selection!.bounds;
    final reshape = drag(bounds[2], bounds[3], (i) => i * 1.0, (i) => i * 2.0, corner: core.Corner.shape);
    bounds = core.frame(width: w, height: h, frameIntervalUs: interval).selection!.bounds;
    final rotate = drag((bounds[0] + bounds[2]) / 2, bounds[1] - selectionRotateHandle,
      (i) => i * 3.0, (i) => i * 3.0);
    final recolor = us(() {
      core.restyleSelection(highlighter: false, color: 0xFFD93025, merge: false);
      frame();
    });
    int median(List<int> v) => (v.toList()..sort())[v.length ~/ 2];
    int worst(List<int> v) => v.reduce((a, b) => a > b ? a : b);
    debugPrint('Selection benchmark selected=$count box=${box ~/ 1000} ms '
      'move median=${median(move) ~/ 1000} ms worst=${worst(move) ~/ 1000} ms '
      'resize median=${median(resize) ~/ 1000} ms worst=${worst(resize) ~/ 1000} ms '
      'reshape median=${median(reshape) ~/ 1000} ms worst=${worst(reshape) ~/ 1000} ms '
      'rotate median=${median(rotate) ~/ 1000} ms worst=${worst(rotate) ~/ 1000} ms '
      'recolor=${recolor ~/ 1000} ms; first/last frame move ${move.first ~/ 1000}/${move.last ~/ 1000} '
      'resize ${resize.first ~/ 1000}/${resize.last ~/ 1000} rotate ${rotate.first ~/ 1000}/${rotate.last ~/ 1000} ms');
    expect(box, lessThan(100000));
    expect(median(move), lessThan(16667));
    expect(median(resize), lessThan(16667));
    expect(median(rotate), lessThan(16667));
    expect(recolor, lessThan(200000));
    pictures.dispose();
  });
}
