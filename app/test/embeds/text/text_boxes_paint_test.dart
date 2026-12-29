import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/text_boxes.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedFrame, EmbedKind, TextEmbed, TypedPageOut;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart';

const _view = Size(800, 600);

TextEmbed? _read(int id) => TextEmbed(text: '**Box** $id\nwords', color: 0xFF000000, size: 20, wrap: 0, stamp: 1);

List<EmbedFrame> _crowd({double zoom = 0.5, Offset shift = Offset.zero}) => [
  for (var i = 0; i < 144; i++)
    EmbedFrame(
      id: i, name: '', assetId: 0, textStamp: 1, kind: EmbedKind.text, pageWidth: 120, damaged: false, selected: false,
      fullLength: false, seeThrough: true,
      rect: Float64List.fromList([i % 12 * 130 * zoom + shift.dx, i ~/ 12 * 90 * zoom + shift.dy, 120 * zoom, 70 * zoom]),
    ),
];

Future<Uint8List> _shot(TextBoxes texts, List<EmbedFrame> frames) async {
  final recorder = ui.PictureRecorder();
  texts.paint(Canvas(recorder)..clipRect(Offset.zero & _view), frames, _view, 1);
  final picture = recorder.endRecording();
  final image = await picture.toImage(_view.width.toInt(), _view.height.toInt());
  final bytes = (await image.toByteData())!.buffer.asUint8List();
  picture.dispose();
  image.dispose();
  return bytes;
}

int _inkIn(Uint8List pixels, Rect area) {
  var ink = 0;
  for (var y = area.top.toInt(); y < area.bottom; y++) {
    for (var x = area.left.toInt(); x < area.right; x++) {
      ink += pixels[(y * _view.width.toInt() + x) * 4 + 3];
    }
  }
  return ink;
}

void main() {
  setUpAll(loadTextFonts);

  test('a far preview with a missing first image ignores later images on the sheet', () {
    final texts = TextBoxes(
      readPage: (_) => TypedPageOut(text: '![Missing](asset:1)\n\n![Other](asset:2)',
          images: Uint32List.fromList([1, 2]), paperWidthMm: 210, paperHeightMm: 297, stamp: 1),
      readImageInfo: (id) => id == 2 ? (8, 8) : null,
    );
    addTearDown(texts.dispose);
    final frame = EmbedFrame(id: 1, name: 'Page', assetId: 0, textStamp: 1, kind: EmbedKind.page, pageWidth: 600,
        damaged: false, selected: false, fullLength: false, seeThrough: false, rect: Float64List.fromList([0, 0, 100, 140]));
    const ink = Color(0xff000000), paper = Color(0xffffffff);
    final layout = texts.pageOf(frame, ink: ink, paper: paper)!;
    expect(layout.images.map((image) => (image.sheet, image.missing)), [(0, true), (0, false)]);
    final recorder = ui.PictureRecorder();
    texts.paintPage(Canvas(recorder), frame, _view, ink: ink, paper: paper, farPreview: true,
        imageOf: (id, _) => fail('Unexpected preview lookup for $id'));
    recorder.endRecording().dispose();
  });

  Future<Uint8List> fresh(List<EmbedFrame> frames) async {
    final texts = TextBoxes(read: _read);
    final pixels = await _shot(texts, frames);
    texts.dispose();
    return pixels;
  }

  testWidgets('shared pictures release unused text and draw directly when full', (tester) async => tester.runAsync(() async {
    final texts = TextBoxes(read: _read);
    await _shot(texts, _crowd());
    final memory = texts.memory;
    expect(memory.used, greaterThan(0));
    memory.relieve(hidden: false);
    expect(memory.used, greaterThan(0));
    await _shot(texts, []);
    memory.relieve(hidden: false);
    expect(memory.used, 0);
    texts.dispose();
    final direct = TextBoxes(read: _read, memory: PictureMemory(limit: 1));
    expect(_inkIn(await _shot(direct, _crowd()), Offset.zero & _view), greaterThan(0));
    expect(direct.memory.used, 0);
    direct.dispose();
  }));

  testWidgets('crowded text is drawn sharp again once the view rests', (tester) async => tester.runAsync(() async {
    final texts = TextBoxes(read: _read);
    await _shot(texts, _crowd());
    for (final view in [_crowd(shift: const Offset(7.5, 3.25)), _crowd(zoom: 0.55), _crowd(zoom: 0.6, shift: const Offset(-40, 0))]) {
      final moving = await _shot(texts, view);
      expect(_inkIn(moving, Offset.zero & _view), greaterThan(_inkIn(await fresh(view), Offset.zero & _view) * 0.8));
      late Uint8List rested;
      for (var i = 0; i < 10; i++) {
        rested = await _shot(texts, view);
      }
      expect(rested, await fresh(view));
    }
    texts.dispose();
  }));

  testWidgets('a text that is deleted, moved or typed in leaves no ghost in crowded text', (tester) async => tester.runAsync(() async {
    final texts = TextBoxes(read: _read);
    final all = _crowd();
    await _shot(texts, all);
    final gone = all[40];
    final place = gone.pictureRect;
    expect(_inkIn(await _shot(texts, all), place), greaterThan(0));
    expect(_inkIn(await _shot(texts, [...all]..remove(gone)), place), 0);
    final [left, top, width, height] = gone.rect;
    final moved = EmbedFrame(id: gone.id, name: '', assetId: 0, textStamp: 1, kind: EmbedKind.text, pageWidth: 120, damaged: false,
        selected: true, fullLength: false, seeThrough: true, rect: Float64List.fromList([left + 500, top, width, height]));
    await _shot(texts, all);
    final dragged = await _shot(texts, [for (final frame in all) frame.id == gone.id ? moved : frame]);
    expect(_inkIn(dragged, place), 0);
    expect(_inkIn(dragged, moved.pictureRect), greaterThan(0));
    texts.dispose();
  }));
}
