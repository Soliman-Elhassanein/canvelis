import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';
import 'vello_pixel_compare.dart';

const _size = Size(1000, 700);
const _inside = Rect.fromLTRB(440, 290, 560, 410);
const _outside = Rect.fromLTRB(145, 345, 205, 465);

void _select() {
  core.setTool(tool: core.Tool.select);
  core.setSelectMode(mode: core.SelectMode.rectangle);
  core.pointerDown(id: BigInt.one, x: 374, y: 224, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: 626, y: 476, tUs: BigInt.from(4000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000));
}

void _rotate(core.FrameOut frame) {
  final [left, top, right, _] = frame.selection!.bounds;
  final x = (left + right) / 2, y = top - selectionRotateHandle;
  core.pointerDown(id: BigInt.two, x: x, y: y, tUs: BigInt.from(16000));
  core.pointerMove(id: BigInt.two, x: x + 110, y: y + 60, tUs: BigInt.from(32000));
}

void _drop() => core.pointerUp(id: BigInt.two, tUs: BigInt.from(48000));

void _recolor() => core.restyleSelection(highlighter: false, color: 0xffd93025, merge: false);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('recolor immediately after rotating dense ink, then undo only the color', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 100000);
    await tester.pumpWidget(appAt(_size));
    await tester.pump();
    final ratio = tester.view.devicePixelRatio;
    core.FrameOut frame() => canvasPainter(tester).frame;
    final pictures = canvasPainter(tester).presenter as FlutterPresenter;
    final tiles = pictures.vello;
    final direct = tiles is DirectVelloTiles ? tiles : null;

    Future<void> refresh() async {
      coreChanged(tester);
      await tester.pump();
    }

    bool committed(core.FrameOut? before) {
      final shown = pictures.screenFrame;
      return shown != null && !identical(shown, before) && shown.selection?.pivot.isNotEmpty != true &&
          pictures.lastInkPath != InkPresentationPath.unknown && pictures.settled(shown) &&
          (direct == null || direct.usedInLastPaint && direct.texture?.exactCovering == true);
    }

    Future<void> waitForCommit(core.FrameOut? before) async {
      for (var i = 0; i < 300; i++) {
        if (committed(before)) return;
        await tester.pump(const Duration(milliseconds: 8));
      }
      fail('No committed ink on ${pictures.lastInkPathName}, texture failure ${direct?.texture?.failure}');
    }

    await waitForCommit(null);
    _select();
    await refresh();
    final selected = core.selectionCount();
    expect(selected, inInclusiveRange(8000, 12000));
    expect(selected, 10419);
    _rotate(frame());
    await refresh();
    expect(frame().selection!.angle.abs(), greaterThan(0.5));
    _drop();
    await refresh();
    final before = pictures.screenFrame;
    final watch = Stopwatch()..start();
    _recolor();
    await refresh();
    final previewUs = watch.elapsedMicroseconds;
    final immediate = committed(before);
    final previewPath = pictures.lastInkPathName;
    final meshes = pictures.debugLastChangedMeshTiles;
    final change = frame().changed!;
    final damage = Rect.fromLTRB(change.left, change.top, change.right, change.bottom);
    final preview = screenPixels(ratio);
    if (!immediate) await waitForCommit(before);
    final committedUs = immediate ? previewUs : watch.elapsedMicroseconds;
    final path = pictures.lastInkPathName;
    final edited = await (immediate ? preview : screenPixels(ratio));
    expect(core.selectionCount(), selected);
    final beforeUndo = pictures.screenFrame;
    core.undo();
    await refresh();
    await waitForCommit(beforeUndo);
    final undone = await screenPixels(ratio);
    expect(core.selectionCount(), 0);
    final undoPath = pictures.lastInkPathName;
    await tester.pumpWidget(const SizedBox.shrink());

    core.FrameOut fullFrame() => core.frame(width: _size.width, height: _size.height, frameIntervalUs: BigInt.from(16667));
    core.loadScene(seed: BigInt.zero, strokes: 100000);
    fullFrame();
    _select();
    _rotate(fullFrame());
    _drop();

    Future<ByteData> redraw() async {
      core.invalidateTiles();
      final fresh = FlutterPresenter()..viewport = _size;
      try {
        final out = fullFrame();
        fresh.update(out);
        final recorder = ui.PictureRecorder();
        fresh.paintExportScreen(ui.Canvas(recorder)..scale(ratio), out, pixelRatio: ratio);
        return await picturePixels(recorder.endRecording(), _size, ratio);
      } finally {
        fresh.dispose();
      }
    }

    final rotated = await redraw();
    _recolor();
    final recolored = await redraw();
    expect(damage.intersect(_inside), _inside);
    expect(damage.overlaps(_outside), isFalse);
    PixelComparison compare(ByteData shown, ByteData reference, Rect roi) => comparePixelBuffers(
      shown, reference, width: (_size.width * ratio).round(), height: (_size.height * ratio).round(),
      pixelRatio: ratio, roi: roi,
    );
    expect(compare(rotated, recolored, _inside).farFraction, greaterThan(0.5));
    for (final (step, shown, reference) in [
      ('preview', await preview, recolored),
      ('commit', edited, recolored),
      ('undo', undone, rotated),
    ]) {
      for (final roi in [_inside, _outside]) {
        final diff = compare(shown, reference, roi);
        final reason = '$step $roi ${diff.toJson()}';
        expect(diff.ink, greaterThan(1000), reason: reason);
        expect(diff.farFraction, lessThan(0.08), reason: reason);
        expect(diff.strayFraction, lessThan(0.08), reason: reason);
      }
    }
    debugPrint('Selection repair selected=$selected dpr=$ratio damage=${damage.width * damage.height} '
        'changed_mesh_tiles=$meshes preview_us=$previewUs preview_path=$previewPath '
        'first_correct_commit_us=$committedUs commit_path=$path undo_path=$undoPath');
  });
}
