import 'package:flutter/widgets.dart';

import '../src/rust/api.dart' show EmbedFrame, EmbedKind;
import 'embed_pill.dart' show PillAction;

typedef ResizePinned = void Function(EmbedFrame embed, Rect rect, {required double width, required bool commit});

sealed class EmbedSizing {
  const EmbedSizing();
}

final class ScaledSizing extends EmbedSizing {
  const ScaledSizing();
}

final class ReflowSizing extends EmbedSizing {
  const ReflowSizing({required this.least, required this.resize});

  final Size least;
  final ResizePinned resize;
}

typedef EditorRoom = ({
  Size viewport,
  Rect area,
  Rect clearArea,
  List<Rect> panels,
  Rect? labels,
  bool covered,
});

class EmbedSurface {
  const EmbedSurface({
    required this.kind,
    required this.sizing,
    required this.floats,
    required this.editingHoldsPill,
    required this.editing,
    required this.shown,
    required this.title,
    required this.actions,
    this.tools,
    required this.editor,
    required this.keep,
    required this.finish,
    required this.dispose,
  });

  final EmbedKind kind;
  final EmbedSizing sizing;
  final bool floats;
  final bool editingHoldsPill;
  final int? Function() editing;
  final bool Function(EmbedFrame embed) shown;
  final String Function(EmbedFrame embed) title;
  final List<PillAction> Function(int id) actions;
  final Widget Function(int id)? tools;
  final Widget? Function(EditorRoom room) editor;
  final bool Function() keep;
  final bool Function() finish;
  final VoidCallback dispose;
}

class EmbedSurfaces {
  EmbedSurfaces(List<EmbedSurface> surfaces) : _byKind = {for (final surface in surfaces) surface.kind: surface} {
    if (_byKind.length != surfaces.length) throw ArgumentError('Two surfaces share one embed kind.');
  }

  const EmbedSurfaces.none() : _byKind = const {};

  final Map<EmbedKind, EmbedSurface> _byKind;

  EmbedSurface? of(EmbedKind kind) => _byKind[kind];

  bool editing(EmbedFrame embed) => of(embed.kind)?.editing() == embed.id;

  bool holdsPill(EmbedFrame embed) => editing(embed) && of(embed.kind)!.editingHoldsPill;

  bool scales(EmbedFrame embed) => embed.kind == EmbedKind.sound || of(embed.kind)?.sizing is ScaledSizing;

  List<Widget> editors(EditorRoom room) => [for (final surface in _byKind.values) ?surface.editor(room)];

  bool keep() => _byKind.values.every((surface) => surface.keep());

  bool finish() => _byKind.values.every((surface) => surface.finish());

  void dispose() {
    for (final surface in _byKind.values) {
      surface.dispose();
    }
  }
}
