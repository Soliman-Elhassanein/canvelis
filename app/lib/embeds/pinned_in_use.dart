import 'dart:ui';

import '../canvas/render/embed_images.dart' show PinnedPicture, EmbedKindName;
import '../canvas/render/pinned_card.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind;
import 'pdf_windows.dart';
import 'visual_windows.dart';
import 'web_windows.dart';

class PinnedInUse {
  PinnedInUse({this.visuals, required this.websites, required this.pdfs, required this.focusCanvas});

  final VisualWindows? visuals;
  final WebWindows websites;
  final PdfWindows pdfs;
  final VoidCallback focusCanvas;

  final _cards = <int, EmbedFrame>{};

  int? get id => visuals?.pinned ?? websites.used ?? pdfs.focused;

  Rect shownRect(EmbedFrame embed) => embed.kind == EmbedKind.visual && visuals != null
      ? visuals!.draftRect(embed.id, embed.pictureRect, embed.pageZoom)
      : embed.pictureRect;

  bool takesPresses(EmbedFrame embed) => switch (embed.kind) {
    EmbedKind.image || EmbedKind.text || EmbedKind.page || EmbedKind.sound || EmbedKind.mindMap => false,
    EmbedKind.visual || EmbedKind.web => true,
    EmbedKind.pdf => !embed.fullLength,
  };

  bool scrolls(EmbedFrame embed) => switch (embed.kind) {
    EmbedKind.image || EmbedKind.text || EmbedKind.page || EmbedKind.sound || EmbedKind.mindMap => false,
    EmbedKind.visual => visuals?.pinned == embed.id,
    EmbedKind.pdf => pdfs.scrolls(embed.id),
    EmbedKind.web => websites.scrolls(embed.id),
  };

  void keepAwake(EmbedFrame embed) {
    if (embed.kind == EmbedKind.web) websites.keepAwake(embed.id);
  }

  bool live(int id) => visuals?.pinned == id || websites.live(id) || pdfs.inUse(id);

  bool shown(EmbedFrame embed) => embed.pdf && !embed.fullLength || visuals?.pinned == embed.id || websites.loaded(embed.id);

  void use(EmbedFrame embed, [String? address]) {
    if (embed.kind == EmbedKind.visual) {
      websites.release();
      pdfs.release();
      return;
    }
    if (visuals?.pinned != null) visuals!.rest();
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
    if (visuals?.pinned != null) visuals!.rest();
    websites.release();
    pdfs.release();
    focusCanvas();
  }

  void follow(List<EmbedFrame> shown) {
    _cards
      ..addAll({for (final embed in shown) if (embed.kind.windowed && embed.kind != EmbedKind.page && live(embed.id)) embed.id: embed})
      ..removeWhere((id, _) => !live(id));
  }

  Iterable<EmbedFrame> outOfView(List<EmbedFrame> shown) =>
      _cards.values.where((card) => !shown.any((embed) => embed.id == card.id));
}
