import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../src/rust/api.dart' show FrameOut, SpaceKind;
import 'image_import.dart';

/// The paper and cover pictures the frames need, decoded once each and kept until [dispose].
/// The paper and cover panels add the pictures they decode to [images] too.
class PaperImages {
  PaperImages({required this.bytesOf, required this.coverId, required this.onLoaded});

  /// The stored bytes of image asset [id], or null when there is none.
  final Uint8List? Function(int id) bytesOf;

  /// The cover's image asset of a canvas of pages, or null.
  final int? Function() coverId;

  /// A picture finished decoding and is in [images].
  final void Function() onLoaded;

  final Map<int, ui.Image> images = {};
  final Set<int> _loading = {};
  bool _disposed = false;

  /// Starts decoding the pictures [frame] shows that are not decoded yet.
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
