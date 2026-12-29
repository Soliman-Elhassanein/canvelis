import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_screen_upload.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart' show loadExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _enabled = bool.fromEnvironment('IMAGE_UPLOAD_CAPACITY');
const _requireGpu = bool.fromEnvironment('REQUIRE_GPU');
const _side = 32;
const _bytes = _side * _side * 4;

class _CountedBridge extends BridgeCompositor {
  _CountedBridge(DynamicLibrary library)
      : generation = library.lookupFunction<Uint64 Function(Uint64), int Function(int)>('canvelis_image_generation'),
        uploads = library.lookupFunction<Int64 Function(Uint64), int Function(int)>('canvelis_image_uploads');

  final int Function(int) generation;
  final int Function(int) uploads;
  final generations = <int>[];
  final beforeCompose = <int>[];
  final retired = <int>[];
  final writes = <int>[];
  final puts = <int>[];
  final drops = <int>[];
  int gpuFrames = 0;
  int cpuFrames = 0;

  @override
  Future<bool> put(int id, ui.Image image) async {
    puts.add(id);
    final accepted = await super.put(id, image);
    if (accepted) {
      generations.add(generation(id));
      beforeCompose.add(uploads(id));
    }
    return accepted;
  }

  @override
  void drop(int id) {
    retired.add(generation(id));
    writes.add(uploads(id));
    super.drop(id);
    drops.add(id);
  }

  @override
  Future<Composed?> compose(VelloScene scene) async {
    final result = await super.compose(scene);
    if (result == null) return null;

    if (result.gpu) {
      gpuFrames++;
    } else {
      cpuFrames++;
    }
    return result;
  }
}

Future<ui.Image> _picture(void Function(ui.Canvas) draw) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(_side, _side);
  } finally {
    picture.dispose();
  }
}

Future<void> _expectCenter(ui.Image image, int rgba) async {
  try {
    final pixels = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    expect(pixels.getUint32((_side ~/ 2 * _side + _side ~/ 2) * 4), rgba);
  } finally {
    image.dispose();
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('native screen image registrations survive camera changes and retire by generation', (tester) async {
    final library = await loadExternalLibrary(RustLib.kDefaultExternalLibraryLoaderConfig);
    await RustLib.init(externalLibrary: library);
    core.newCanvas();
    final frame = core.frame(width: 32, height: 32, frameIntervalUs: BigInt.from(16667));
    final bridge = _CountedBridge(library.ffiDynamicLibrary);
    final memory = PictureMemory(limit: 3 * _bytes);
    addTearDown(bridge.trim);
    final red = await _picture((c) => c.drawColor(const ui.Color(0xffff0000), ui.BlendMode.src));
    addTearDown(red.dispose);
    final blue = await _picture((c) => c.drawColor(const ui.Color(0xff0000ff), ui.BlendMode.src));
    addTearDown(blue.dispose);
    final upload = ScreenUpload(bridge, memory: memory);
    final first = upload.ids.idOf(red), second = upload.ids.idOf(blue);

    Future<VelloScene> render(ui.Image image, int step) async {
      final canvas = VelloCanvas(const ui.Size.square(32), 1, upload.ids.idOf)
        ..translate(step / 8, step / 16)
        ..scale(1 + step / 128)
        ..drawImage(image, ui.Offset.zero, ui.Paint());
      final scene = canvas.finish()!;
      expect(upload.submit(ScreenUploadRequest(scene, frame, 1, 0, const [])), isFalse);
      await upload.whenIdle;
      final id = scene.images.keys.single;
      expect(bridge.generation(id), bridge.generations.last);
      expect(bridge.uploads(id), upload.gpu ? 1 : 0);
      expect(memory.used, 2 * _bytes);
      final shown = await _picture((c) => expect(upload.show(c), isTrue));
      await _expectCenter(shown, identical(image, red) ? 0xff0000ff : 0x0000ffff);
      return scene;
    }

    Future<void> expectMissing(VelloScene scene) async {
      final id = scene.images.keys.single;
      expect(bridge.generation(id), 0);
      expect(bridge.uploads(id), -1);
      final result = await bridge.compose(scene);
      result?.image.dispose();
      expect(result, isNull, reason: 'The native registry still resolves a dropped image');
    }

    late VelloScene replacement;
    try {
      late VelloScene original;
      for (var step = 0; step < 64; step++) {
        original = await render(red, step);
        expect(bridge.puts, [first]);
        expect(bridge.drops, isEmpty);
      }
      replacement = await render(blue, 63);
      expect(bridge.puts, [first, second]);
      expect(bridge.drops, [first]);
      await expectMissing(original);

      memory.relieve(hidden: false);
      expect(memory.used, _bytes);
      expect(bridge.drops, [first, second]);
      await expectMissing(replacement);
      replacement = await render(blue, 64);
      expect(bridge.puts, [first, second, second]);
    } finally {
      upload.dispose();
    }
    expect(memory.used, 0);
    expect(bridge.drops, bridge.puts);
    await expectMissing(replacement);

    expect(await bridge.put(second, red), isTrue);
    try {
      final replay = await bridge.compose(replacement);
      await _expectCenter(replay!.image, 0xff0000ff);
      expect(bridge.uploads(second), replay.gpu ? 1 : 0);
    } finally {
      bridge.drop(second);
    }
    await expectMissing(replacement);
    expect(bridge.puts, [first, second, second, second]);
    expect(bridge.drops, bridge.puts);
    expect(bridge.gpuFrames + bridge.cpuFrames, 67);
    expect(bridge.beforeCompose, [0, 0, 0, 0], reason: 'Registration alone must not upload a texture');
    expect(bridge.generations, everyElement(greaterThan(0)));
    expect(bridge.generations.toSet(), hasLength(4));
    expect(bridge.retired, bridge.generations);
    if (_requireGpu) expect(bridge.writes, [1, 1, 1, 1]);
    final report = {
      'native_generations': bridge.generations,
      'retired_generations': bridge.retired,
      'native_uploads_by_generation': bridge.writes,
      'native_uploads': bridge.writes.fold<int>(0, (sum, count) => sum + count),
      'bridge_puts': bridge.puts.length,
      'bridge_drops': bridge.drops.length,
      'put_ids': bridge.puts,
      'drop_ids': bridge.drops,
      'gpu_compositions': bridge.gpuFrames,
      'cpu_compositions': bridge.cpuFrames,
      'remaining_screen_bytes': memory.used,
    };
    binding.reportData = {'image_upload_capacity': report};
    stdout.writeln('IMAGE_UPLOAD_CAPACITY ${jsonEncode(report)}');
    if (_requireGpu) expect(bridge.cpuFrames, 0);
  }, skip: !_enabled);
}
