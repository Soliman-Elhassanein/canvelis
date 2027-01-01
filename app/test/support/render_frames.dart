import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';

import 'frames.dart' show markOf;

const _inks = [0xFF4E342E, 0xFFC62828, 0xFF2E7D32, 0xFF6A1B9A, 0xFFEF6C00, 0xFF0277BD];
const liveColor = 0xFF00897B;
const floatingColor = 0xFFAD1457;

int inkColor(BigInt tile) => _inks[(tile % BigInt.from(_inks.length)).toInt()];

Float32List f32(List<double> values) => Float32List.fromList(values);

Mesh triangles(List<double> positions) => Mesh(
  vertices: f32(positions),
  indices: Uint32List.fromList(List.generate(positions.length ~/ 2, (i) => i)),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

Mesh box(double l, double t, double r, double b) => triangles([l, t, r, t, l, b, r, t, r, b, l, b]);

Mesh square(double l, double t, double r, double b, {int copies = 1}) => Mesh(
  vertices: Float32List(0),
  indices: Uint32List(0),
  outlinePoints: f32([for (var i = 0; i < copies; i++) ...[l, t, r, t, r, b, l, b]]),
  outlineCounts: Uint32List.fromList(List.filled(copies, 4)),
);

const wide = ui.Size(2048, 1200);

Mesh spread(double left, double top, {double right = 620, double bottom = 0}) {
  final low = bottom == 0 ? 360 - top : bottom;
  final [first, second] = [square(left, top, left + 10, top + 10), square(right - 10, low - 10, right, low)];
  return Mesh(
    vertices: Float32List(0),
    indices: Uint32List(0),
    outlinePoints: f32([...first.outlinePoints, ...second.outlinePoints]),
    outlineCounts: Uint32List.fromList([4, 4]),
  );
}

StyleRun styled(Mesh mesh, int color, {bool highlighter = false}) => StyleRun(
  color: color,
  isHighlighter: highlighter,
  indexStart: 0,
  indexCount: mesh.outlineCounts.isEmpty ? mesh.indices.length : 0,
  outlineStart: 0,
  outlineCount: mesh.outlineCounts.length,
  outlinePointStart: 0,
  bounds: f32([-100, -100, 200, 200]),
);

final _bases = <BigInt, int>{};

VisibleTile tile(Object id, {Mesh? mesh, double x = 0, double y = 0, double scale = 1, bool highlighter = false, int? base}) {
  final key = id is BigInt ? id : BigInt.from(id as int);
  if (base != null || mesh != null) _bases[key] = base ?? (_bases[key] ?? 0) + 1;
  return VisibleTile(
    id: key,
    transform: Transform(scale: scale, translateX: x, translateY: y),
    changedMesh: mesh,
    changedStyles: mesh == null ? null : [styled(mesh, inkColor(key), highlighter: highlighter)],
    bounds: Float32List(4),
    base: BigInt.from(_bases[key] ?? 1),
  );
}

EmbedFrame pinned(int id, int asset, List<double> ltwh) =>
    EmbedFrame(id: id, assetId: asset, name: '', rect: Float64List.fromList(ltwh), kind: EmbedKind.image, textStamp: 0, pageWidth: 340, damaged: false, selected: false, fullLength: false, seeThrough: false);

SelectionOut selected({
  Mesh? mesh,
  List<VisibleTile>? lifted,
  required List<double> bounds,
  required List<double> pivot,
  List<double> outline = const [],
  double dx = 0,
  double dy = 0,
  double angle = 0,
  double scale = 1,
  Stretch? stretch,
}) => SelectionOut(
  hasEmbed: false,
  hasInk: true,
  outline: f32(outline),
  bounds: f32(pivot.isEmpty ? bounds : [
    for (final (i, side) in bounds.indexed) pivot[i % 2] + [dx, dy][i % 2] + scale * (side - pivot[i % 2]),
  ]),
  mesh: mesh,
  styles: mesh == null ? null : [styled(mesh, floatingColor)],
  lifted: lifted,
  pivot: f32(pivot),
  scale: scale,
  angle: angle,
  stretch: stretch,
  moved: f32([dx, dy]),
);

const white = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xFFFFFFFF,
  basePattern: PaperPattern.blank, spacingMm: 8, marginEnabled: false, marginMm: 25,
  lineColor: 0xFFD6DCE6, imageCoverFit: true);
const _still = Transform(scale: 1, translateX: 0, translateY: 0);

FrameOut infinite(
  List<VisibleTile> tiles, {
  BigInt? assistantRevision,
  AssistantPinOut? assistantPin,
  BigInt? presentationEpoch,
  List<EmbedFrame> images = const [],
  SelectionOut? selection,
  Mesh? live,
  PaperSpecOut? paper = white,
  InfinitePatternFrame? pattern,
  int? view,
  RestedInk? rested,
  InkMark? mark,
  ChangedInk? changed,
}) => FrameOut(
  assistantRevision: assistantRevision,
  assistantPin: assistantPin,
  presentationEpoch: presentationEpoch,
  changed: changed,
  mark: mark ?? markOf(tiles),
  viewRevision: view,
  rested: rested,
  floatingEmbeds: const [],
  pinnedEmbeds: images,
  tiles: tiles,
  activeMesh: live ?? triangles([]),
  activeStyle: live == null ? null : styled(live, liveColor),
  activeTransform: live == null ? null : _still,
  selection: selection,
  infinitePaper: paper,
  infinitePattern: pattern,
  spaceKind: SpaceKind.infinite,
  pages: const [],
  activePageIndex: 0,
  pageCount: 0,
);

PageFrameOut page(int id, List<double> ltrb, List<VisibleTile> tiles,
        {List<EmbedFrame> images = const [], Mesh? live, bool overflow = false, PaperSpecOut paper = white}) =>
    PageFrameOut(
      pinnedEmbeds: images,
      pageId: BigInt.from(id),
      pageNumber: id,
      rectScreen: f32(ltrb),
      paper: paper,
      tiles: tiles,
      activeMesh: live ?? triangles([]),
      activeStyle: live == null ? null : styled(live, liveColor),
      activeTransform: live == null ? null : _still,
      hasOverflow: overflow,
    );

FrameOut paged(List<PageFrameOut> pages, {SelectionOut? selection, InkMark? mark, int? view, ChangedInk? changed}) => FrameOut(
  changed: changed,
  viewRevision: view,
  mark: mark ?? markOf(const []),
  floatingEmbeds: const [],
  pinnedEmbeds: const [],
  tiles: const [],
  activeMesh: triangles([]),
  selection: selection,
  spaceKind: SpaceKind.pages,
  pages: pages,
  activePageIndex: 0,
  pageCount: pages.length,
);

BigInt pageTile(int page, int tile) => BigInt.from(page) << 32 | BigInt.from(tile);
