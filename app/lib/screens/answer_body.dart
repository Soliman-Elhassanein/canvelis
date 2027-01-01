import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../rich/rich_image.dart';
import '../rich/rich_source.dart' as rich;
import 'answer_render.dart';

class AnswerBody extends StatefulWidget {
  const AnswerBody(this.source, {super.key});

  final String source;

  @override
  State<AnswerBody> createState() => _AnswerBodyState();
}

class _AnswerBodyState extends State<AnswerBody> {
  Color? _ink;
  int _generation = 0;
  late Future<List<InlineSpan>> _content;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ink = Theme.of(context).colorScheme.onSurface;
    if (_ink == ink) return;
    _ink = ink;
    _content = _render(widget.source, ink, ++_generation);
  }

  @override
  void didUpdateWidget(AnswerBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) _content = _render(widget.source, _ink!, ++_generation);
  }

  Future<List<InlineSpan>> _render(String source, Color ink, int generation) async {
    final spans = planAnswer(source);
    if (spans == null) return [TextSpan(text: source)];
    final children = <InlineSpan>[];
    var pixels = 4 * 1024 * 1024;
    for (final span in spans) {
      if (!mounted || generation != _generation) return const [];
      if (pixels <= 0) {
        children.add(TextSpan(text: source.substring(span.start)));
        break;
      }
      final literal = source.substring(span.start, span.end);
      final side = math.min(1024.0, math.sqrt(pixels).floorToDouble());
      final bounds = RichImageBounds(maxWidth: side, maxHeight: side);
      final image = switch (span) {
        rich.RichMath(:final tex, :final display) =>
          await renderMathImage(tex, display: display, color: ink, fontSize: display ? 21 : 17, bounds: bounds),
        rich.RichDiagram(:final source) => await renderMermaidImage(source, bounds: bounds),
        rich.RichText() => null,
      };
      if (image == null || image.width * image.height > pixels) {
        children.add(TextSpan(text: literal));
        continue;
      }
      pixels -= image.width * image.height;
      final diagram = span is rich.RichDiagram;
      children.add(WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: ColoredBox(
          color: diagram ? Colors.white : Colors.transparent,
          child: Image.memory(
            image.bytes,
            semanticLabel: literal,
            width: image.width / (diagram ? 2 : 1),
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => Text(literal),
          ),
        ),
      ));
      if (diagram && literal.endsWith('\n')) children.add(const TextSpan(text: '\n'));
    }
    return children;
  }

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: FutureBuilder<List<InlineSpan>>(
      future: _content,
      builder: (_, snapshot) {
        if (snapshot.connectionState != ConnectionState.done || !snapshot.hasData) return Text(widget.source);
        return Text.rich(TextSpan(children: snapshot.data));
      },
    ),
  );
}
