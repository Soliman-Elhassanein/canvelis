import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../src/rust/api.dart' show FrameOut, SpaceKind;
import 'image_import.dart';

class PaperImages {
  PaperImages({required this.bytesOf, required this.coverId, required this.onLoaded});

  final Uint8List? Function(int id) bytesOf;

  final int? Function() coverId;

  final void Function() onLoaded;

  final Map<int, ui.Image> images = {};
  final Set<int> _loading = {};
  bool _disposed = false;

  void need(FrameOut frame) {
    final needed = <int>{
      ?frame.infinitePaper?.imageAssetId,
      for (final page in frame.pages) ?page.paper.imageAssetId,
      if (frame.spaceKind == SpaceKind.pages) ?coverId(),
    };
    for (final id in needed) {
      if (images.containsKey(id) || _loading.contains(id)) continue;
      _loading.add(id);
      final bytes = bytesOf(id);
      if (bytes == null) {
        _loading.remove(id);
        continue;
      }
      unawaited(decodeUiImage(bytes).then((image) {
        _loading.remove(id);
        if (image == null) return;
        if (_disposed) {
          image.dispose();
          return;
        }
        images[id]?.dispose();
        images[id] = image;
        onLoaded();
      }));
    }
  }

  void dispose() {
    _disposed = true;
    for (final image in images.values) {
      image.dispose();
    }
    images.clear();
  }
}
