import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../canvas/render/picture_memory.dart';
import '../src/rust/api.dart' show FrameOut, SpaceKind;

class PaperImages implements PictureFile {
  PaperImages({required this.bytesOf, required this.coverId, required this.onLoaded, required this.memory}) {
    memory.join(this);
  }

  final PictureMemory memory;
  Set<int> _needed = {};

  @override
  int get bytes => images.values.fold(_making, (sum, image) => sum + image.width * image.height * 4);

  @override
  int get shownBytes => bytes;

  @override
  void letGo(Kept rank, int bytes) {
    if (rank == Kept.shown) _keep(const {});
  }

  void _keep(Set<int> ids) {
    _needed = ids;
    for (final id in images.keys.toList()) {
      if (!ids.contains(id)) images.remove(id)!.dispose();
    }
  }

  final Uint8List? Function(int id) bytesOf;

  final int? Function() coverId;

  final void Function() onLoaded;

  final Map<int, ui.Image> images = {};
  final Set<int> _loading = {};
  int _making = 0;

  void need(FrameOut frame) {
    if (memory.hidden) return;
    _keep(<int>{
      ?frame.infinitePaper?.imageAssetId,
      for (final page in frame.pages) ?page.paper.imageAssetId,
      if (frame.spaceKind == SpaceKind.pages) ?coverId(),
    });
    for (final id in _needed) {
      if (images.containsKey(id) || _loading.contains(id)) continue;
      _loading.add(id);
      final bytes = bytesOf(id);
      if (bytes == null) {
        _loading.remove(id);
        continue;
      }
      unawaited(_load(id, bytes));
    }
  }

  Future<void> _load(int id, Uint8List data) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    var reserved = 0;
    final ui.Image image;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(data);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final size = descriptor.width * descriptor.height * 4;
      if (!_needed.contains(id)) return;
      memory.room(size, Kept.shown);
      reserved = size;
      _making += reserved;
      codec = await descriptor.instantiateCodec();
      image = (await codec.getNextFrame()).image;
    } on Exception {
      return;
    } finally {
      _loading.remove(id);
      _making -= reserved;
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
    if (!_needed.contains(id)) {
      image.dispose();
      return;
    }
    images[id] = image;
    onLoaded();
  }

  void dispose() {
    memory.leave(this);
    _keep(const {});
  }
}
