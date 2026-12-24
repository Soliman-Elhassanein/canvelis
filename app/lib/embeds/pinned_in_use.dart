import '../src/rust/api.dart' show EmbedFrame;
import 'pdf_windows.dart';
import 'web_windows.dart';

class PinnedInUse {
  PinnedInUse({required this.websites, required this.pdfs});

  final WebWindows websites;
  final PdfWindows pdfs;
  int _asked = 0;

  int? get id => websites.used ?? pdfs.used;

  Future<void> use(EmbedFrame embed, [String? address]) async {
    final asked = ++_asked;
    await (embed.pdf ? websites.leave() : pdfs.leave());
    if (asked != _asked) return;
    await (embed.pdf ? pdfs.use(embed.id) : websites.use(embed.id, address));
  }

  Future<void> leave() async {
    _asked++;
    await Future.wait([websites.leave(), pdfs.leave()]);
  }
}
