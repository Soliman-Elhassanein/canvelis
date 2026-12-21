import 'dart:math' as math;
import 'dart:typed_data';

import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

var _seq = 0;
var _timeUs = 0;

core.FrameOut _frame() =>
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(8333));

void _gesture(List<(double, double)> path) {
  final id = BigInt.from(++_seq);
  core.pointerDown(
    id: id,
    x: path.first.$1,
    y: path.first.$2,
    pressure: 0.4,
    tUs: BigInt.from(_timeUs += 100000),
  );
  for (final (x, y) in path.skip(1)) {
    core.pointerMove(
      id: id,
      x: x,
      y: y,
      pressure: 0.55 + 0.3 * math.sin(x / 13),
      tUs: BigInt.from(_timeUs += 4000),
    );
  }
  core.pointerUp(id: id, tUs: BigInt.from(_timeUs += 4000));
  _frame();
}

void _visitLog10(int z) {
  if ((core.zoomGauge().currentLog10 - z).abs() > 1e-6) {
    expect(core.setZoomLog10(targetLog10: z.toDouble(), keepHistory: false), isTrue);
  }
  _frame();
  expect(core.zoomGauge().currentLog10, closeTo(z, 1e-5));
}

List<double> _rectBounds(List<double> b) => [b[0], b[1], b[2], b[3]];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  for (final z in const [-100, -50, -6, 0, 6, 50, 100]) {
    test('curved pressure edit, transform, erase, undo/redo and reopen at 10^$z', () async {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      _frame();
      _visitLog10(z);

      core.setTool(tool: core.Tool.draw);
      for (var j = 0; j < 3; j++) {
        _gesture(List.generate(
          61,
          (i) => (340.0 + 3 * i, 300.0 + 50 * j + 18 * math.sin(i * 0.35 + j)),
        ));
      }
      expect(_frame().tiles, isNotEmpty);

      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      _gesture(const [(290, 240), (580, 470)]);
      expect(core.selectionCount(), 3);

      core.cloneSelection();
      final clonedBounds = _rectBounds(_frame().selection!.bounds);
      expect(core.selectionCount(), 3);

      final cx0 = (clonedBounds[0] + clonedBounds[2]) / 2;
      final cy0 = (clonedBounds[1] + clonedBounds[3]) / 2;
      _gesture([(cx0, cy0), (cx0 + 80, cy0 + 30), (cx0 + 130, cy0 + 60)]);
      final movedBounds = _rectBounds(_frame().selection!.bounds);
      expect(movedBounds[0] - clonedBounds[0], closeTo(130, 0.5));
      expect(movedBounds[1] - clonedBounds[1], closeTo(60, 0.5));

      core.resizeSelectionStep(px: 32);
      final resizedBounds = _rectBounds(_frame().selection!.bounds);
      expect(resizedBounds[2] - resizedBounds[0], greaterThan(movedBounds[2] - movedBounds[0]));

      final rx = (resizedBounds[0] + resizedBounds[2]) / 2;
      final ry = (resizedBounds[1] + resizedBounds[3]) / 2;
      _gesture([(rx, resizedBounds[1] - 40), (rx + 60, resizedBounds[1] - 10), (rx + 100, ry)]);
      final rotatedBounds = _rectBounds(_frame().selection!.bounds);
      expect(rotatedBounds[2] - rotatedBounds[0], closeTo(resizedBounds[3] - resizedBounds[1], 0.5));

      core.undo();
      _frame();
      core.redo();
      _frame();

      core.clearSelection();
      core.setTool(tool: core.Tool.eraseStroke);
      _gesture([(340, 300), (520, 300)]);
      core.undo();
      _frame();

      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.lasso);
      _gesture([
        (rotatedBounds[0] - 20, rotatedBounds[1] - 20),
        (rotatedBounds[2] + 20, rotatedBounds[1] - 20),
        (rotatedBounds[2] + 20, rotatedBounds[3] + 20),
        (rotatedBounds[0] - 20, rotatedBounds[3] + 20),
        (rotatedBounds[0] - 20, rotatedBounds[1] - 20),
      ]);
      final beforeReopenCount = core.selectionCount();
      final beforeReopenBounds = _rectBounds(_frame().selection!.bounds);
      expect(beforeReopenCount, greaterThanOrEqualTo(3));

      final id = Uint8List(16);
      final doc = await core.saveDocument(canvasId: id);
      await core.openDocument(bytes: doc);
      expect(_frame().tiles, isNotEmpty);
      expect(core.zoomGauge().currentLog10, closeTo(z, 1e-5));
      expect(await core.saveDocument(canvasId: id), orderedEquals(doc));

      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.lasso);
      _gesture([
        (rotatedBounds[0] - 20, rotatedBounds[1] - 20),
        (rotatedBounds[2] + 20, rotatedBounds[1] - 20),
        (rotatedBounds[2] + 20, rotatedBounds[3] + 20),
        (rotatedBounds[0] - 20, rotatedBounds[3] + 20),
        (rotatedBounds[0] - 20, rotatedBounds[1] - 20),
      ]);
      expect(core.selectionCount(), beforeReopenCount);
      final afterReopenBounds = _rectBounds(_frame().selection!.bounds);
      for (var i = 0; i < 4; i++) {
        expect(afterReopenBounds[i], closeTo(beforeReopenBounds[i], 0.5));
      }
    });
  }

  test('movement across coordinate and block boundaries preserves destination and reopen integrity', () async {
    for (final z in const [-6, 0, 6]) {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      _frame();
      _visitLog10(z);

      core.setTool(tool: core.Tool.draw);
      for (var j = 0; j < 2; j++) {
        _gesture(List.generate(41, (i) => (180.0 + 3 * i, 180.0 + 30 * j + 10 * math.sin(i * 0.3))));
      }
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      _gesture(const [(140, 140), (340, 260)]);
      expect(core.selectionCount(), 2);
      final startBounds = _rectBounds(_frame().selection!.bounds);
      final sx = (startBounds[0] + startBounds[2]) / 2;
      final sy = (startBounds[1] + startBounds[3]) / 2;

      _gesture([(sx, sy), (sx + 200, sy + 140), (sx + 420, sy + 280)]);
      final destBounds = _rectBounds(_frame().selection!.bounds);
      expect(destBounds[0] - startBounds[0], closeTo(420, 0.5));
      expect(destBounds[1] - startBounds[1], closeTo(280, 0.5));

      core.clearSelection();
      _gesture(const [(140, 140), (340, 260)]);
      expect(core.selectionCount(), 0);

      final doc = await core.saveDocument(canvasId: Uint8List(16));
      await core.openDocument(bytes: doc);
      _frame();
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      _gesture([
        (destBounds[0] - 15, destBounds[1] - 15),
        (destBounds[2] + 15, destBounds[3] + 15),
      ]);
      expect(core.selectionCount(), 2);
      final reopenedBounds = _rectBounds(_frame().selection!.bounds);
      for (var i = 0; i < 4; i++) {
        expect(reopenedBounds[i], closeTo(destBounds[i], 0.5));
      }
    }
  });

  test('one canvas with seven depths revisits and selects local ink before and after reopen', () async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    _frame();
    const levels = [-100, -50, -6, 0, 6, 50, 100];
    final expectedBounds = <int, List<double>>{};

    for (final z in levels) {
      _visitLog10(z);
      core.setTool(tool: core.Tool.draw);
      for (var j = 0; j < levels.indexOf(z) + 1; j++) {
        _gesture(List.generate(
          41,
          (i) => (170.0 + 4 * i, 140.0 + 20 * j + 8 * math.sin(i * 0.35 + j)),
        ));
      }
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.lasso);
      _gesture(const [(130, 100), (360, 100), (365, 310), (135, 310), (130, 100)]);
      expect(core.selectionCount(), levels.indexOf(z) + 1);
      expectedBounds[z] = _rectBounds(_frame().selection!.bounds);
      core.clearSelection();
    }

    for (final reopen in const [false, true]) {
      if (reopen) {
        final doc = await core.saveDocument(canvasId: Uint8List(16));
        await core.openDocument(bytes: doc);
        _frame();
      }
      for (final z in levels.reversed) {
        _visitLog10(z);
        core.clearSelection();
        core.setTool(tool: core.Tool.select);
        core.setSelectMode(mode: core.SelectMode.lasso);
        _gesture(const [(130, 100), (360, 100), (365, 310), (135, 310), (130, 100)]);
        expect(core.selectionCount(), levels.indexOf(z) + 1);
        final actual = _rectBounds(_frame().selection!.bounds);
        final expected = expectedBounds[z]!;
        for (var i = 0; i < 4; i++) {
          expect(actual[i], closeTo(expected[i], 0.5));
        }
        core.clearSelection();
      }
    }
  });

  for (final mode in const [core.SelectMode.rectangle, core.SelectMode.lasso]) {
    test('1x $mode area selection moves and deletes deeply nested 1000x ink with destination verification', () {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      _frame();
      core.setTool(tool: core.Tool.draw);
      _gesture(const [(420, 340), (500, 340), (580, 340)]);

      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      for (var j = 0; j < 3; j++) {
        _gesture(List.generate(41, (i) => (420.0 + 4 * i, 360.0 + 40 * j + 10 * math.sin(i * 0.35 + j))));
      }
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: mode);
      void pickArea() {
        core.clearSelection();
        core.setTool(tool: core.Tool.select);
        core.setSelectMode(mode: mode);
        _gesture(mode == core.SelectMode.rectangle
            ? const [(350, 290), (650, 510)]
            : const [(350, 290), (650, 290), (650, 510), (350, 510), (350, 290)]);
      }

      pickArea();
      expect(core.selectionCount(), 3);
      final originalDeepBounds = _rectBounds(_frame().selection!.bounds);
      core.clearSelection();

      core.zoomAt(x: 500, y: 400, factor: 0.001);
      _frame();
      expect(core.zoomGauge().currentLog10, closeTo(0, 1e-6));

      pickArea();
      expect(core.selectionCount(), 4);
      final selBounds = _rectBounds(_frame().selection!.bounds);
      final cx = (selBounds[0] + selBounds[2]) / 2;
      final cy = (selBounds[1] + selBounds[3]) / 2;
      _gesture([(cx, cy), (cx + 50, cy + 25), (cx + 100, cy + 50)]);
      core.clearSelection();
      _frame();

      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      pickArea();
      expect(core.selectionCount(), 0);

      core.zoomAt(x: 500, y: 400, factor: 0.001);
      core.pan(dx: -100, dy: -50);
      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      pickArea();
      expect(core.selectionCount(), 3);
      final destDeepBounds = _rectBounds(_frame().selection!.bounds);
      for (var i = 0; i < 4; i++) {
        expect(destDeepBounds[i], closeTo(originalDeepBounds[i], 2.0));
      }

      core.clearSelection();
      core.zoomAt(x: 500, y: 400, factor: 0.001);
      core.pan(dx: 100, dy: 50);
      core.undo();
      _frame();
      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      pickArea();
      expect(core.selectionCount(), 3);
      final undoneDeepBounds = _rectBounds(_frame().selection!.bounds);
      for (var i = 0; i < 4; i++) {
        expect(undoneDeepBounds[i], closeTo(originalDeepBounds[i], 2.0));
      }

      core.clearSelection();
      core.zoomAt(x: 500, y: 400, factor: 0.001);
      _frame();
      pickArea();
      expect(core.selectionCount(), 4);
      core.deleteSelection();
      core.clearSelection();
      _frame();
      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      pickArea();
      expect(core.selectionCount(), 0);
    });

    test('hidden-only 1000x selection at 1x uses minimum box and moves ink cleanly ($mode)', () {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      _frame();
      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      core.setTool(tool: core.Tool.draw);
      for (var j = 0; j < 3; j++) {
        _gesture(List.generate(41, (i) => (420.0 + 4 * i, 360.0 + 40 * j + 10 * math.sin(i * 0.35 + j))));
      }
      core.zoomAt(x: 500, y: 400, factor: 0.001);
      _frame();

      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: mode);
      _gesture(mode == core.SelectMode.rectangle
          ? const [(440, 340), (560, 460)]
          : const [(440, 340), (560, 340), (560, 460), (440, 460), (440, 340)]);
      expect(core.selectionCount(), 3);
      final box = _rectBounds(_frame().selection!.bounds);
      expect(box[2] - box[0], greaterThanOrEqualTo(96.0 - 1e-3));
      expect(box[3] - box[1], greaterThanOrEqualTo(96.0 - 1e-3));

      final cx = (box[0] + box[2]) / 2;
      final cy = (box[1] + box[3]) / 2;
      _gesture([(cx, cy), (cx + 120, cy + 60)]);
      core.clearSelection();
      _frame();

      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      _gesture(const [(350, 290), (650, 510)]);
      expect(core.selectionCount(), 0);

      core.zoomAt(x: 500, y: 400, factor: 0.001);
      core.pan(dx: -120, dy: -60);
      core.zoomAt(x: 500, y: 400, factor: 1000);
      _frame();
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      _gesture(const [(350, 290), (650, 510)]);
      expect(core.selectionCount(), 3);
    });
  }

  test('tap selection and erasers respect visibility while area selection includes nested 1000x ink', () {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    _frame();
    core.zoomAt(x: 500, y: 400, factor: 1000);
    _frame();
    core.setTool(tool: core.Tool.draw);
    for (var j = 0; j < 3; j++) {
      _gesture(List.generate(41, (i) => (420.0 + 4 * i, 360.0 + 40 * j + 10 * math.sin(i * 0.35 + j))));
    }
    core.zoomAt(x: 500, y: 400, factor: 0.001);
    _frame();

    core.setTool(tool: core.Tool.select);
    core.setSelectMode(mode: core.SelectMode.rectangle);
    _gesture(const [(500, 400), (501, 400)]);
    expect(core.selectionCount(), 0);

    core.setTool(tool: core.Tool.eraseStroke);
    _gesture(const [(480, 400), (520, 400)]);
    core.setTool(tool: core.Tool.erasePart);
    _gesture(const [(480, 400), (520, 400)]);

    core.zoomAt(x: 500, y: 400, factor: 1000);
    _frame();
    core.setTool(tool: core.Tool.select);
    core.setSelectMode(mode: core.SelectMode.rectangle);
    _gesture(const [(350, 290), (650, 510)]);
    expect(core.selectionCount(), 3);

    core.clearSelection();
    core.zoomAt(x: 500, y: 400, factor: 0.001);
    _frame();
    core.setTool(tool: core.Tool.select);
    core.setSelectMode(mode: core.SelectMode.lasso);
    _gesture(const [(440, 340), (560, 340), (560, 460), (440, 460), (440, 340)]);
    expect(core.selectionCount(), 3);
  });
}
