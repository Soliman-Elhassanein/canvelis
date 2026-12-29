import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously, kProfileMode;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _enabled = bool.fromEnvironment('PROFILE_PIXEL_RUNS');
const _size = Size(256, 192);
const _colors = [0xffed3521, 0xff17bd68, 0xff274ad9, 0xffdbb829];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (_enabled) setUpAll(() => RustLib.init());

  for (final path in _Path.values) {
    testWidgets('matched pixel presentation ${path.name}', (tester) async {
      final expected = _reference();
      final boundary = GlobalKey();
      final frame = _Frame();
      try {
        for (var sample = 0; sample <= 10; sample++) {
          final watch = Stopwatch()..start();
          if (sample == 0) await frame.create(path);
          final created = sample == 0 ? watch.elapsedMicroseconds : 0;
          await tester.pumpWidget(VelloGlCollector(
            child: Align(
              alignment: Alignment.topLeft,
              child: RepaintBoundary(
                key: boundary,
                child: SizedBox.fromSize(size: _size, child: frame.widget()),
              ),
            ),
          ));
          final pumped = watch.elapsedMicroseconds;
          final box = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final image = await box.toImage(pixelRatio: 1);
          try {
            final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
            watch.stop();
            if (frame.failure != null) throw DirectUnavailable(frame.failure!);
            expect((image.width, image.height), (256, 192));
            _validate(bytes!, expected, path, sample);
            debugPrintSynchronously(jsonEncode({
              'profile': 'pixel_runs',
              'profileMode': kProfileMode,
              'path': path.name,
              'phase': sample == 0 ? 'cold' : 'warm',
              'sample': sample,
              'createAndTransferUs': created,
              'pumpUs': pumped - created,
              'readbackUs': watch.elapsedMicroseconds - pumped,
              'totalUs': watch.elapsedMicroseconds,
              'readbackBytes': bytes.lengthInBytes,
              ...frame.details,
            }));
          } finally {
            image.dispose();
          }
        }
      } on DirectUnavailable catch (error) {
        debugPrintSynchronously(jsonEncode({'path': path.name, 'unavailable': error.reason}));
        markTestSkipped(error.reason);
      } finally {
        await tester.pumpWidget(const VelloGlCollector(child: SizedBox.shrink()));
        await frame.dispose();
        await tester.pump();
      }
    }, skip: !_enabled);
  }
}

Iterable<(Rect, int)> _fills() sync* {
  for (var row = 0; row < 28; row++) {
    for (var col = 0; col < 32; col++) {
      final rect = Rect.fromLTWH(3 + 8.0 * col, 9 + 6.0 * row, 4, 5);
      yield (rect, _colors[(row + 3 * col) % _colors.length]);
    }
  }
}

ByteData _reference() {
  final bytes = ByteData(256 * 192 * 4);
  for (final (rect, argb) in _fills()) {
    for (var y = rect.top.toInt(); y < rect.bottom; y++) {
      for (var x = rect.left.toInt(); x < rect.right; x++) {
        bytes.setUint32((y * 256 + x) * 4, ((argb & 0xffffff) << 8) | (argb >>> 24));
      }
    }
  }
  return bytes;
}

void _validate(ByteData actual, ByteData expected, _Path path, int sample) {
  expect(actual.lengthInBytes, expected.lengthInBytes);
  for (var i = 0; i < expected.lengthInBytes; i += 4) {
    final wanted = expected.getUint32(i), got = actual.getUint32(i);
    if (got != wanted) {
      fail('${path.name} sample $sample at (${i ~/ 4 % 256}, ${i ~/ 1024}) '
          'expected RGBA ${wanted.toRadixString(16)}, got ${got.toRadixString(16)}');
    }
  }
}

enum _Path { flutterDirect, imageCpu, imageGpu, runs, directTexture }

class _Frame {
  final details = <String, Object>{};
  late void Function(Canvas) draw;
  ui.Image? image;
  int? target;
  bool transportOpened = false;
  int? texture;
  String? failure;

  Widget widget() {
    final id = texture;
    if (id != null) return Texture(textureId: id, filterQuality: FilterQuality.none);
    return CustomPaint(painter: _Painter(draw));
  }

  Future<void> create(_Path path) async {
    if (path == _Path.flutterDirect) {
      final paths = [
        for (final (rect, color) in _fills()) (Path()..addRect(rect), Paint()..color = Color(color)),
      ];
      draw = (canvas) {
        for (final (shape, paint) in paths) {
          canvas.drawPath(shape, paint);
        }
      };
      return;
    }

    final recorder = VelloCanvas(_size, 1, (_) => throw StateError('unexpected image'));
    for (final (rect, color) in _fills()) {
      recorder.drawRect(rect, Paint()..color = Color(color));
    }
    final scene = recorder.finish()!;
    details['sceneBytes'] = scene.words.lengthInBytes + scene.values.lengthInBytes +
        scene.points.lengthInBytes + scene.counts.lengthInBytes;
    switch (path) {
      case _Path.imageCpu:
      case _Path.imageGpu:
        final gpu = path == _Path.imageGpu;
        final result = await BridgeCompositor(preferGpu: gpu).compose(scene);
        if (result == null) throw const DirectUnavailable('Vello composition returned null');
        image = result.image;
        if (result.gpu != gpu) throw const DirectUnavailable('requested image backend unavailable, fallback rejected');
        details['rgbaBytes'] = scene.outputBytes;
        final paint = Paint()..filterQuality = FilterQuality.none;
        draw = (canvas) => canvas.drawImage(result.image, Offset.zero, paint);
      case _Path.runs:
        final runs = core.velloScreenRuns(
          width: scene.width,
          height: scene.height,
          words: scene.words,
          values: scene.values,
          points: scene.points,
          counts: scene.counts,
        );
        if (runs == null) throw const DirectUnavailable('Vello screen runs returned null');
        details['runBytes'] = runs.lengthInBytes;
        details['vertexBytes'] = runs.length ~/ 4 * 48;
        details['indexBytes'] = runs.length ~/ 4 * 12;
        draw = (canvas) {
          ScreenInk.drawRuns(canvas, runs, 0, 0, BlendMode.srcOver, 1);
        };
      case _Path.directTexture:
        await _direct(scene);
      case _Path.flutterDirect:
        throw StateError('already handled');
    }
  }

  Future<void> _direct(VelloScene scene) async {
    const renderer = RustDirectCore();
    final transport = ChannelInkTransport.shared;
    final native = await renderer.open().catchError((Object error) => throw DirectUnavailable('$error'));
    final id = native.id.toInt();
    target = id;
    details['adapter'] = native.adapter;
    transport.onFailed = (_, reason) => failure = reason;
    final slots = await transport.open(native);
    transportOpened = true;
    final tile = core.VelloInkTile(
      id: BigInt.one,
      points: scene.points,
      counts: scene.counts,
      runs: [
        for (var i = 0; i < scene.counts.length; i++)
          core.VelloInkRun(
            color: scene.words[i * 3 + 1],
            outlineStart: i,
            outlineCount: 1,
            outlinePointStart: i * 8,
          ),
      ],
    );
    final frame = await renderer.render(id, 1, [tile], [tile.id], core.VelloPicture(
      width: scene.width,
      height: scene.height,
      pages: const [],
      placements: [core.VelloPlacement(tile: tile.id, scale: 1, angle: 0, dx: 0, dy: 0)],
    ));
    if (frame.status == core.VelloDirectStatus.invalid) fail('invalid direct scene');
    if (frame.status != core.VelloDirectStatus.ready) throw DirectUnavailable('render: ${frame.status}');
    await transport.present(id, frame.slot, 1,
        retire: const [], drop: const [], width: frame.width, height: frame.height);
    texture = slots[frame.slot];
  }

  Future<void> dispose() async {
    image?.dispose();
    if (target case final id?) {
      try {
        if (transportOpened) await ChannelInkTransport.shared.close(id);
      } finally {
        await const RustDirectCore().close(id);
      }
    }
  }
}

class _Painter extends CustomPainter {
  _Painter(this.draw);

  final void Function(Canvas) draw;

  @override
  void paint(Canvas canvas, Size size) => draw(canvas);

  @override
  bool shouldRepaint(_Painter oldDelegate) => true;
}
