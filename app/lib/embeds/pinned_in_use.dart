import 'package:flutter/foundation.dart';

import '../canvas/render/embed_images.dart' show PinnedPicture, EmbedKindName;
import '../src/rust/api.dart' show EmbedFrame, EmbedKind;
import 'pdf_windows.dart';
import 'web_windows.dart';

class PinnedInUse {
  PinnedInUse({required this.websites, required this.pdfs, required this.focusCanvas});

  final WebWindows websites;
  final PdfWindows pdfs;
  final VoidCallback focusCanvas;

  final _cards = <int, EmbedFrame>{};

  int? get id => websites.used ?? pdfs.focused;

  bool takesPresses(EmbedFrame embed) => switch (embed.kind) {
    EmbedKind.image || EmbedKind.visual || EmbedKind.text => false,
    EmbedKind.pdf => pdfs.inUse(embed.id),
    EmbedKind.web => true,
  };

  bool scrolls(EmbedFrame embed) => switch (embed.kind) {
    EmbedKind.image || EmbedKind.visual || EmbedKind.text => false,
    EmbedKind.pdf => pdfs.scrolls(embed.id),
    EmbedKind.web => websites.scrolls(embed.id),
  };

  void keepAwake(EmbedFrame embed) {
    if (embed.kind == EmbedKind.web) websites.keepAwake(embed.id);
  }

  bool live(int id) => websites.live(id) || pdfs.inUse(id);

  bool shown(int id) => websites.loaded(id) || pdfs.shown(id);

  void use(EmbedFrame embed, [String? address]) {
    if (embed.pdf) {
      websites.release();
      pdfs.use(embed.id);
    } else if (embed.kind == EmbedKind.web) {
      pdfs.release();
      websites.use(embed.id, address);
    }
  }

  void release() {
    if (id == null) return;
    websites.release();
    pdfs.release();
    focusCanvas();
  }

  void follow(List<EmbedFrame> shown) {
    _cards
      ..addAll({for (final embed in shown) if (embed.kind.windowed && live(embed.id)) embed.id: embed})
      ..removeWhere((id, _) => !live(id));
  }

  Iterable<EmbedFrame> outOfView(List<EmbedFrame> shown) =>
      _cards.values.where((card) => !shown.any((embed) => embed.id == card.id));
}
