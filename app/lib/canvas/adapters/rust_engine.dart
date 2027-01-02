import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../src/rust/api.dart' as core;
import '../../src/rust/scene.dart' show VisibleTile;
import '../../src/rust/export.dart' show ExportSnapshotHandle;
import '../app/map_requests.dart';
import '../app/pdf_layout.dart';
import '../app/pdf_marks.dart';
import '../app/pdf_pages.dart';
import '../app/ports.dart';
import '../app/values.dart';
import 'pdf_mark_data.dart';

Iterable<(double, double)> dashSample(double width, double length) sync* {
  final spans = core.dashSample(width: width, length: length);
  for (var i = 0; i < spans.length; i += 2) {
    yield (spans[i], spans[i + 1]);
  }
}

bool _revision(BigInt value) => value > BigInt.zero && value.bitLength <= 64;

bool _id(int value) => value > 0 && value <= 0xffffffff;

bool mapBatchFits(List<core.MapEditIn> edits, int images) {
  if (edits.isEmpty || edits.length > 4096 || images > 20) return false;
  var bytes = 0;
  var samples = 0;
  var photos = 0;
  var imports = 0;
  for (final edit in edits) {
    for (final id in [edit.topic, edit.parent, edit.item]) {
      if (id != null && !_id(id)) return false;
    }
    final index = edit.index;
    if (index != null && (index < 0 || index > 128)) return false;
    for (final text in [edit.text, edit.content?.text?.text]) {
      if (text == null) continue;
      if (text.length > 200000 - bytes) return false;
      bytes += utf8.encode(text).length;
      if (bytes > 200000) return false;
    }
    final photo = edit.content?.photo;
    if (photo != null) {
      if (++photos > 200 || photo.assetId < 0 || photo.assetId > 0xffffffff) return false;
      if (photo.assetId == 0) imports++;
    }
    final ink = edit.content?.ink;
    if (ink == null) continue;
    if (ink.points.length % 3 != 0 || ink.fillOpacity < 0 || ink.fillOpacity > 100 ||
        ink.color < 0 || ink.color > 0xffffffff) {
      return false;
    }
    final solid = ink.dash?.solidFrom;
    if (solid != null && (solid < 0 || solid >= ink.points.length ~/ 3)) return false;
    samples += ink.points.length ~/ 3;
    if (samples > 200000) return false;
  }
  return imports == images;
}

class _RustApproval implements MapApproval {
  _RustApproval(this._approval);

  final core.MapApproval _approval;

  @override
  (MapTopicRef?, MapProblem?) apply(BigInt revision) {
    if (!_revision(revision)) return (null, MapProblem.busy);
    final (applied, problem) = core.applyMap(approval: _approval, revision: revision);
    return (applied == null ? null : (map: applied.$1, source: applied.$2, topic: applied.$3), problem?.app);
  }
}

class RustEngine implements CanvasEngine, MapEngine {
  BigInt? _held;
  (int, BigInt)? replay;
  void clearReplay() {
    if (replay != null) core.clearReplay();
    replay = null;
  }

  List<core.ReplayStroke> replayStrokes(int group, (int, int)? prefix) => core.replayLayerPaths(group: group, prefix: prefix);
  void recordLaser(int phase, double x, double y) => core.recordLaser(phase: phase, x: x, y: y);
  List<(int, BigInt, double, double)> laserReplay(BigInt key, BigInt at) => core.laserReplay(key: key, at: at);
  final _sheets = <BigInt, List<VisibleTile>>{};

  @override
  void pointerDown(PointerSample sample) => core.pointerDown(id: BigInt.from(sample.pointer), x: sample.x,
      y: sample.y, pressure: sample.pressure, tUs: BigInt.from(sample.timeUs));

  @override
  void startPull(PointerSample sample, SelectionCorner corner) => core.startPull(id: BigInt.from(sample.pointer),
      x: sample.x, y: sample.y, corner: corner.bridge);

  @override
  void pointerMove(PointerSample sample) => core.pointerMove(id: BigInt.from(sample.pointer), x: sample.x,
      y: sample.y, pressure: sample.pressure, tUs: BigInt.from(sample.timeUs));

  @override
  void pointerUp(int pointer, int timeUs) => core.pointerUp(id: BigInt.from(pointer), tUs: BigInt.from(timeUs));

  @override
  void finishStroke() => core.finishStroke();

  @override
  void cancelStroke() => core.cancelStroke();

  @override
  bool straightenStroke() => core.straightenStroke();

  @override
  void pan(double dx, double dy, {double? pullFraction}) => core.pan(dx: dx, dy: dy, pullFraction: pullFraction);

  @override
  void zoomAt(double x, double y, double factor) => core.zoomAt(x: x, y: y, factor: factor);

  @override
  BigInt navigationRevision() => core.navigationRevision();

  @override
  void setTool(CanvasTool tool) => core.setTool(tool: tool.bridge);

  @override
  void setSelectMode(CanvasSelectMode mode) => core.setSelectMode(mode: mode.bridge);

  @override
  void setShape(CanvasShape shape, {required bool dashed, required int fillOpacity}) => core.setShapeStyle(kind: shape.bridge, dashed: dashed, fillOpacity: fillOpacity);

  @override
  void setShapeExact(bool exact) => core.setShapeExact(exact: exact);

  @override
  void setSmoothing(double strength) => core.setSmoothing(strength: strength);

  @override
  void setPrediction(bool on) => core.setPrediction(on_: on);

  @override
  void setPenStyle(BrushStyle style, {required PenKind kind}) {
    core.setPenKind(ballpoint: kind == PenKind.ballpoint, dashed: kind == PenKind.dashed);
    core.setPenStyle(color: style.color, widthPx: style.widthPx);
  }

  @override
  void setHighlighterStyle(BrushStyle style) =>
      core.setHighlighterStyle(color: style.color, widthPx: style.widthPx);

  @override
  int selectionCount() => core.selectionCount();

  @override
  void clearSelection() => core.clearSelection();

  @override
  bool copySelection() => core.copySelection();

  @override
  void cutSelection() => core.cutSelection();

  @override
  void cloneSelection() => core.cloneSelection();

  @override
  void deleteSelection() => core.deleteSelection();

  @override
  void nudgeSelection(double dx, double dy) => core.nudgeSelection(dx: dx, dy: dy);

  @override
  void resizeSelectionStep(double px) => core.resizeSelectionStep(px: px);

  @override
  void restyleSelection({required bool highlighter, int? color, double? widthPx, required bool merge}) =>
      core.restyleSelection(highlighter: highlighter, color: color, widthPx: widthPx, merge: merge);

  @override
  bool canPaste() => core.canPaste();

  @override
  void paste(double x, double y) => core.paste(x: x, y: y);

  @override
  bool canUndo() => core.canUndo();

  @override
  bool takeBackDot(double x, double y) => core.takeBackDot(x: x, y: y);

  @override
  bool canRedo() => core.canRedo();

  @override
  void undo() => core.undo();

  @override
  void redo() => core.redo();

  @override
  void home() => core.home();

  @override
  void fitAll() => core.fitAll();

  @override
  bool jumpToPage(int index, int fitMode) => core.jumpToPage(index: index, fitMode: fitMode);

  @override
  bool zoomStep(double factor) => core.zoomStep(factor: factor);

  @override
  bool setZoomLog10(double targetLog10, {required bool keepHistory}) =>
      core.setZoomLog10(targetLog10: targetLog10, keepHistory: keepHistory);

  @override
  bool jumpToBookmark(int index) => core.jumpToBookmark(index: index);

  @override
  bool viewBack() => core.viewBack();

  @override
  bool canViewBack() => core.canViewBack();

  @override
  void minimapBeginNavigation(double aspect) => core.minimapBeginNavigation(aspect: aspect);

  @override
  void minimapJumpNormalized(double nx, double ny) => core.minimapJumpNormalized(nx: nx, ny: ny);

  @override
  void minimapEndNavigation() => core.minimapEndNavigation();

  void loadBlank() => core.loadScene(seed: BigInt.zero, strokes: 0);

  bool inkAboveEmbed(double x, double y) => core.inkAboveEmbed(x: x, y: y);

  @override
  void selectEmbeds(List<int> ids) => core.selectEmbeds(ids: ids);

  @override
  bool goToEmbed(int id, double width, double height, double dx, double dy) =>
      core.goToEmbed(id: id, width: width, height: height, offset: (dx, dy));

  @override
  bool setFloatingEmbedState(int id, FloatingImageState state) => core.setFloatingEmbedState(id: id, state: state.bridge);

  @override
  bool floatEmbed(int id) => core.floatEmbed(id: id);

  @override
  int? addMindMap(BigInt revision, String name, {(double, double)? at, NewMapLayout layout = NewMapLayout.twoSided}) =>
      _revision(revision) && name.length <= 255 && utf8.encode(name).length <= 255
          ? core.addMindMap(revision: revision, name: name, at: at, layout: layout.bridge)
          : null;

  int? addPopulatedMindMap(BigInt revision, List<String> headings) =>
      _revision(revision) ? core.addPopulatedMindMap(revision: revision, headings: headings) : null;

  String? mapBranchHeadings(int id, BigInt source, int root) =>
      core.mapBranchHeadings(id: id, source: source, root: root);

  String? previewMapProposal(int id, BigInt source, int root, String changes) =>
      core.previewMapProposal(id: id, source: source, root: root, changes: changes);

  int? applyMapProposal(BigInt revision, int id, BigInt source, int root, String changes) =>
      core.applyMapProposal(revision: revision, id: id, source: source, root: root, changes: changes);

  @override
  BigInt canvasGeneration() => core.canvasGeneration();

  @override
  List<MapRow>? mapBranch(MapTopicRef branch) {
    if (!_id(branch.map) || !_id(branch.topic)) return null;
    final headings = mapBranchHeadings(branch.map, branch.source, branch.topic);
    return headings == null
        ? null
        : [
            for (final [id as int, parent as int?, heading as String, collapsed as bool] in jsonDecode(headings) as List)
              (id: id, parent: parent, heading: heading, collapsed: collapsed),
          ];
  }

  @override
  MapCheck checkMap(BigInt generation, MapTopicRef? branch, List<MapStep> steps, MapSpace space) => _mapCheck(
    core.checkMap(
      generation: generation,
      id: branch?.map ?? 0,
      source: branch?.source ?? BigInt.zero,
      root: branch?.topic ?? 0,
      changes: jsonEncode([for (final step in steps) [step.action.name, step.target, step.heading]]),
      space: core.MapSpace(at: space.at, area: space.room?.area, panels: space.room?.panels ?? const []),
      layout: space.layout.bridge,
    ),
  );

  @override
  MapCheck checkMapBranch(BigInt generation, MapTopicRef branch, MapBranchStep step) => _mapCheck(
    core.checkMapBranch(
      generation: generation,
      id: branch.map,
      source: branch.source,
      root: branch.topic,
      step: core.MapBranchStep(
        action: step.action.bridge,
        topic: step.topic,
        target: step.target,
        by: step.by,
      ),
    ),
  );

  MapCheck _mapCheck(core.MapCheck check) {
    final landing = check.landing;
    return (
      topics: [
        for (final topic in check.topics)
          (
            heading: topic.heading,
            rect: topic.rect,
            parent: topic.parent,
            collapsed: topic.collapsed,
            depth: topic.depth,
            primary: topic.primary,
            headingAt: topic.headingAt,
            headingSize: topic.headingSize,
            centered: topic.centered,
            connector: topic.connector,
            items: topic.items,
          ),
      ],
      revealsHidden: check.revealsHidden,
      landing: landing == null ? null : (page: landing.page, rect: landing.rect),
      approval: check.approval == null ? null : _RustApproval(check.approval!),
      problem: check.problem?.app,
      topic: check.change,
    );
  }

  @override
  BigInt? sourceRevision(int id) => _id(id) ? core.sourceRevision(id: id) : null;

  core.MindMapOut? mindMap(int id, BigInt revision) =>
      _revision(revision) && _id(id) ? core.mindMap(id: id, revision: revision) : null;

  (int, int)? mindMapHit(BigInt revision, double x, double y) =>
      _revision(revision) ? core.mindMapHit(revision: revision, x: x, y: y) : null;

  core.MindMapTurn? beginMindMapEdit(int id, BigInt revision) =>
      _revision(revision) && _id(id) ? core.beginMindMapEdit(id: id, revision: revision) : null;

  void cancelMindMapEdit(core.MindMapTurn turn) => core.cancelMindMapEdit(turn: turn);

  int? editMindMap(core.MindMapTurn turn, List<core.MapEditIn> edits, List<core.IntakeItem> images) {
    if (!mapBatchFits(edits, images.length)) {
      cancelMindMapEdit(turn);
      return null;
    }
    return core.editMindMap(turn: turn, edits: edits, images: images);
  }

  int? inkMindMap(core.MindMapTurn turn, int topic, double scale, List<(double, double, double?, BigInt)> samples) {
    if (!_id(topic) || samples.length > 200000 || samples.any((s) => s.$4.isNegative || s.$4.bitLength > 64)) {
      cancelMindMapEdit(turn);
      return null;
    }
    return core.inkMindMap(turn: turn, topic: topic, scale: scale, samples: samples);
  }

  int? eraseMindMap(core.MindMapTurn turn, int topic, double scale, List<(double, double)> path) {
    if (!_id(topic) || path.length > 200000) {
      cancelMindMapEdit(turn);
      return null;
    }
    return core.eraseMindMap(turn: turn, topic: topic, scale: scale, path: path);
  }

  @override
  bool setAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      core.setAssistantPin(revision: revision, shown: shown, logicalWidth: logicalWidth);

  @override
  bool moveAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      core.moveAssistantPin(revision: revision, shown: shown, logicalWidth: logicalWidth);

  @override
  bool resizeAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      core.resizeAssistantPin(revision: revision, shown: shown, logicalWidth: logicalWidth);

  @override
  bool clearAssistantPin(BigInt revision) => core.clearAssistantPin(revision: revision);

  @override
  bool revealAssistantPin(BigInt revision) => core.revealAssistantPin(revision: revision);

  @override
  bool pinEmbed(int id, List<double> shown, {double? width}) => core.pinEmbed(id: id, shown: shown, width: width);

  @override
  bool pinWeb(int id, List<double> shown, Uint8List png, {double? width}) =>
      core.pinWeb(id: id, shown: shown, width: width, png: png);

  @override
  int? cloneEmbed(int id) => core.cloneEmbed(id: id);

  @override
  int? addPdf(String name, {required String link, required bool original, required List<PdfPages> pages,
      required List<double> rect}) =>
      core.addPdf(name: name, original: original, link: link,
          pages: [for (final part in pages) (part.first, part.count)], rect: rect);

  @override
  int? addWeb(String name, String address, List<double> rect) => core.addWeb(name: name, address: address, rect: rect);

  @override
  bool renewWeb(int id, String address, Uint8List png) => core.renewWeb(id: id, address: address, png: png);

  @override
  bool setWebAddress(int id, String address) => core.setWebAddress(id: id, address: address);

  @override
  bool setPdfView(int id, PdfPlace place) =>
      core.setPdfView(id: id, page: place.page, down: place.down, across: place.across, zoom: place.zoom);

  @override
  bool changePdfMarks(int id, {required List<int> remove, required List<AddPdfMark> add}) =>
      core.changePdfMarks(id: id, remove: remove, add: [for (final change in add) pdfMarkData(change)]);

  @override
  bool relinkPdf(int id, {required String link, required bool original}) =>
      core.relinkPdf(id: id, original: original, link: link);

  @override
  bool keepPdfMarksInCanvas(int id, {required bool stay}) => core.keepPdfMarksInCanvas(id: id, stay: stay);

  int? finishPdfErase(int id, List<int> remove, {required bool outside}) =>
      core.finishPdfErase(id: id, remove: remove, outside: outside)?.toInt();

  @override
  int recordOutsideChange() => core.recordOutsideChange().toInt();

  @override
  List<({int step, bool redone})> takeOutsideSteps() =>
      [for (final step in core.takeOutsideSteps()) (step: step.step.toInt(), redone: step.redone)];

  @override
  bool renameEmbed(int id, String name) => core.renameEmbed(id: id, name: name);

  @override
  bool deleteEmbed(int id) => core.deleteEmbed(id: id);

  @override
  bool copyFloatingEmbed(int id, {required bool cut}) => core.copyFloatingEmbed(id: id, cut: cut);

  @override
  bool moveFloatingEmbed(int id, List<double> rect, {double? width, required bool commit}) =>
      core.moveFloatingEmbed(id: id, rect: rect, width: width, commit: commit);

  @override
  bool startText(double x, double y) => core.startText(x: x, y: y);

  @override
  int? addText(TextContent content, {required double width, required double height}) => core.addStyledText(text: content.text, background: content.background,
      color: content.color, size: content.size, wrap: content.wrap, width: width, height: height);

  @override
  bool setTextBackground(int id, int? background) => core.setTextBackground(id: id, background: background);

  @override
  bool? changeText(int id, TextContent content, {required double width, required double height}) => core.changeText(id: id,
      text: content.text, color: content.color, size: content.size, wrap: content.wrap, width: width, height: height);

  @override
  void keepTyped(int? id, TextContent content, {required double width, required double height}) =>
      core.keepStyledTextDraft(id: id, text: content.text, color: content.color, size: content.size, wrap: content.wrap,
          extent: (width, height), background: content.background);

  @override
  int? addTypedPage(String name, String text, List<int> images, {double? paperWidthMm, double? paperHeightMm,
      required double x, required double y, required double width, required double height}) =>
      core.addTypedPage(name: name, text: text, images: images, paperWidthMm: paperWidthMm, paperHeightMm: paperHeightMm,
          rect: [x, y, width, height]);

  @override
  bool? changeTypedPage(int id, String text, List<int> images, {required double width, required double height}) =>
      core.changeTypedPage(id: id, text: text, images: images, width: width, height: height);

  @override
  void keepTypedPage(int id, String text, List<int> images, {required double width, required double height}) =>
      core.keepTypedPage(id: id, text: text, images: images, width: width, height: height);

  @override
  bool? convertTextToPage(int id, {required double width, required double height}) =>
      core.convertTextToPage(id: id, width: width, height: height);

  @override
  bool resizePinnedEmbed(int id, List<double> rect, {required double width, required bool commit}) =>
      core.resizePinnedEmbed(id: id, rect: rect, width: width, commit: commit);

  @override
  bool reorderEmbed(int id, ImageLayerStep step) => core.reorderEmbed(id: id, step: step.bridge);

  @override
  bool reorderSelection(ImageLayerStep step) => core.reorderSelection(step: step.bridge);

  @override
  int addPage({required bool afterActive}) => core.addPage(afterActive: afterActive);

  @override
  bool duplicatePage(int index) => core.duplicatePage(index: index);

  @override
  bool movePage(int from, int to) => core.movePage(fromIndex: from, toIndex: to);

  @override
  String? deletePage(int index) => core.deletePage(index: index);

  @override
  int pageCount() => core.listPages().length;

  @override
  String? saveBookmark(String name) => core.saveBookmark(name: name);

  @override
  String? renameBookmark(int index, String name) => core.renameBookmark(index: index, newName: name);

  @override
  bool deleteBookmark(int index) => core.deleteBookmark(index: index);

  core.FrameOut frame(double width, double height, int frameIntervalUs, {bool hidePen = false}) {
    final frame = core.frame(width: width, height: height, frameIntervalUs: BigInt.from(frameIntervalUs), held: _held, replay: replay);
    _held = null;
    if (!frame.tilesChangedOnly) _sheets.clear();

    List<VisibleTile> merge(BigInt page, List<VisibleTile> sent) {
      if (frame.tilesChangedOnly && sent.isEmpty) return _sheets[page]!;
      var tiles = sent;
      if (frame.tilesChangedOnly) {
        final changes = {for (final tile in sent) tile.id: tile};
        tiles = [for (final tile in _sheets[page]!) changes[tile.id] ?? tile];
      }
      _sheets[page] = sent.any((tile) => tile.changedMesh != null || tile.addedMesh != null || tile.addedAfter != null)
          ? [
              for (final tile in tiles)
                if (tile.changedMesh == null && tile.addedMesh == null && tile.addedAfter == null)
                  tile
                else
                  VisibleTile(id: tile.id, transform: tile.transform, bounds: tile.bounds,
                      contentGeneration: tile.contentGeneration, clonedFrom: tile.clonedFrom, base: tile.base),
            ]
          : tiles;
      return tiles;
    }

    final result = core.FrameOut(
      assistantRevision: frame.assistantRevision,
      assistantPin: frame.assistantPin,
      replay: frame.replay,
      changed: frame.changed,
      mark: frame.mark,
      presentationEpoch: frame.presentationEpoch,
      viewRevision: frame.viewRevision,
      rested: frame.rested,
      pinnedEmbeds: frame.pinnedEmbeds,
      floatingEmbeds: frame.floatingEmbeds,
      activeMesh: frame.activeMesh,
      activeStyle: frame.activeStyle,
      activeFill: frame.activeFill,
      activeTransform: hidePen ? null : frame.activeTransform,
      activeTip: hidePen ? null : frame.activeTip,
      activeLast: hidePen ? null : frame.activeLast,
      selection: frame.selection,
      spaceKind: frame.spaceKind,
      infinitePaper: frame.infinitePaper,
      infinitePattern: frame.infinitePattern,
      activePageIndex: frame.activePageIndex,
      pageCount: frame.pageCount,
      lastPageBottomY: frame.lastPageBottomY,
      tiles: merge(BigInt.zero, frame.tiles),
      pages: [
        for (final page in frame.pages)
          core.PageFrameOut(
            pinnedEmbeds: page.pinnedEmbeds,
            pageId: page.pageId,
            pageNumber: page.pageNumber,
            rectScreen: page.rectScreen,
            paper: page.paper,
            activeMesh: page.activeMesh,
            activeStyle: page.activeStyle,
            activeFill: page.activeFill,
            activeTransform: hidePen ? null : page.activeTransform,
            selection: page.selection,
            hasOverflow: page.hasOverflow,
            tiles: merge(page.pageId, page.tiles),
          ),
      ],
    );
    _held = frame.tileList;
    return result;
  }
  void invalidateTiles() => core.invalidateTiles();
  void acknowledgeRetainedTiles(List<core.RetainedTileAck> acks) => core.acknowledgeRetainedTiles(acks: acks);
  core.MinimapUpdate minimapUpdate(double aspect, BigInt knownInkRev) =>
      core.minimapUpdate(aspect: aspect, knownInkRev: knownInkRev);
  core.ZoomGaugeOut zoomGauge() => core.zoomGauge();
  String zoomReadout() => core.zoomReadout();
  ExportSnapshotHandle exportSnapshot(double viewportW, double viewportH) =>
      core.exportSnapshot(viewportW: viewportW, viewportH: viewportH);

  core.CanvasSpaceInfo canvasSpaceInfo() => core.canvasSpaceInfo();
  List<core.PageSummaryOut> listPages() => core.listPages();
  String? setPaper(core.PaperSpecOut spec, {required bool allPages}) => core.setPaper(spec: spec, allPages: allPages);
  String? setCover(core.CoverSpecOut cover) => core.setCover(cover: cover);
  int registerImageAsset(List<int> bytes, {required int widthPx, required int heightPx, required bool mimeIsJpeg}) =>
      core.registerImageAsset(bytes: bytes, widthPx: widthPx, heightPx: heightPx, mimeIsJpeg: mimeIsJpeg);
  List<core.BookmarkOut> bookmarks() => core.bookmarks();

  Uint8List? imageAssetBytes(int assetId) => core.imageAssetBytes(assetId: assetId);
  (int, int, bool)? imageAssetInfo(int assetId) => core.imageAssetInfo(assetId: assetId);
  bool Function() captureImageScope() {
    final ticket = core.beginAddImages();
    return () => core.addImages(ticket: ticket, items: const []).status == core.AddStatus.added;
  }

  core.AddBudget pageImageBudget() => core.pageImageBudget();
  List<int> registerPageImages(List<core.IntakeItem> items) => core.registerPageImages(items: items);
  core.LayerRoom layerRoom(int? id) => id == null ? core.selectionLayerRoom() : core.layerRoom(id: id);

  List<core.EmbedListItem> listEmbeds() => core.listEmbeds();
  core.TextEmbed? textEmbed(int id) => core.textEmbed(id: id);
  (double, double, double)? textPlace(int? id) => core.textPlace(id: id);
  @visibleForTesting
  static int debugTypedPageReads = 0;
  @visibleForTesting
  static int debugTypedPageImageReads = 0;

  core.TypedPageOut? typedPage(int id) {
    debugTypedPageReads++;
    return core.typedPage(id: id);
  }

  List<int>? typedPageImages(int id) {
    debugTypedPageImageReads++;
    final ids = core.typedPageImages(id: id);
    return ids == null ? null : List<int>.of(ids);
  }

  int? typedPageStamp(int id) => core.typedPageStamp(id: id);
  (double, double, double)? typedPagePlace(int id) => core.typedPagePlace(id: id);
  int? addRecorder() => core.addRecorder();
  core.AudioState audioState() => core.audioState();
  Future<core.AudioState> pressRecord(int id) => core.pressRecord(id: id);
  Future<core.AudioState> answerRecord(BigInt request, bool allow, String folder, BigInt key) =>
      core.answerRecord(request: request, allow: allow, folder: folder, key: key);
  Future<core.AudioState> stopAudio() => core.stopAudio();
  Future<core.AudioState> stopAudioRequest(BigInt request) => core.stopAudioRequest(request: request);
  Future<core.AudioState> pauseAudio(BigInt owner) => core.pauseAudioRequest(request: owner);
  Future<core.AudioState> seekAudio(BigInt at, {required BigInt owner}) => core.seekAudioRequest(request: owner, at: at);
  Future<core.AudioState> playAudio(int id, String path, BigInt at) => core.playAudio(id: id, path: path, at: at);
  (BigInt, String) newSoundName() => core.newSoundName();
  String? soundName(int id) => core.recorderSound(id: id)?.$1;
  bool attachSound(int id, BigInt key, BigInt samples) => core.setRecorderSound(id: id, key: key, samples: samples);
  bool finishSound(BigInt key, BigInt samples) => core.finishSound(key: key, samples: samples);
  Future<BigInt> soundSamples(String path) => core.soundSamples(path: path);

  int? addAnswerVisual(BigInt revision, String code, (double, double, double, double) rect) =>
      core.addAnswerVisual(revision: revision, code: code, rect: rect);

  int? addAnswerText(BigInt revision, TextContent content, (double, double, double, double) rect) =>
      core.addAnswerText(revision: revision, text: content.text, color: content.color, size: content.size,
          wrap: content.wrap, background: content.background, rect: rect);

  int? addAnswerPage(BigInt revision, String text, (double, double, double, double) rect) =>
      core.addAnswerPage(revision: revision, text: text, rect: rect);

  int addVisual(List<double> rect) => core.addVisualDraft(rect: rect);
  (String, int, int)? visual(int id) => core.visual(id: id);
  bool saveVisual(int id, String code, {required bool first}) =>
      first ? core.setVisualCode(id: id, code: code) : core.addVisualVersion(id: id, code: code);
  bool chooseVisualVersion(int id, int version) => core.chooseVisualVersion(id: id, version: version);
  bool setVisualPicture(int id, Uint8List png) => core.setVisualPicture(id: id, png: png);
  String? webAddress(int id) => core.webAddress(id: id);
  bool gestureActive() => core.gestureActive();
  bool setPdfLength(int id, double? height) => core.setPdfLength(id: id, height: height);

  bool pdfGrewOverContent(int id) => core.pdfGrewOverContent(id: id);

  core.PdfEmbedOut? pdfEmbed(int id) => core.pdfEmbed(id: id);
  List<PdfChange> pdfMarks(int id) => [for (final (index, data) in core.pdfMarks(id: id).indexed) pdfMarkOf(index, data)];
  int embedsLeft() => core.embedsLeft();
  Future<core.PdfCopyOut> copyPdf(String path, {required String folder}) =>
      core.copyPdf(source: path, folder: folder);
}

extension AppMapProblem on core.MapProblem {
  MapProblem get app => switch (this) {
    core.MapProblem.busy => MapProblem.busy,
    core.MapProblem.stale => MapProblem.stale,
    core.MapProblem.request => MapProblem.request,
    core.MapProblem.size => MapProblem.size,
    core.MapProblem.heading => MapProblem.heading,
    core.MapProblem.repeated => MapProblem.repeated,
    core.MapProblem.topic => MapProblem.topic,
    core.MapProblem.place => MapProblem.place,
    core.MapProblem.room => MapProblem.room,
  };
}

extension BridgeNewMapLayout on NewMapLayout {
  core.MapLayout get bridge => switch (this) {
    NewMapLayout.twoSided => core.MapLayout.twoSided,
    NewMapLayout.horizontal => core.MapLayout.horizontal,
    NewMapLayout.vertical => core.MapLayout.vertical,
  };
}

extension BridgeBranchAction on MapBranchAction {
  core.MapBranchAction get bridge => switch (this) {
    MapBranchAction.move => core.MapBranchAction.move,
    MapBranchAction.before => core.MapBranchAction.before,
    MapBranchAction.after => core.MapBranchAction.after,
    MapBranchAction.reparent => core.MapBranchAction.reparent,
    MapBranchAction.collapse => core.MapBranchAction.collapse,
    MapBranchAction.expand => core.MapBranchAction.expand,
  };
}

extension BridgeTool on CanvasTool {
  core.Tool get bridge => switch (this) {
    CanvasTool.draw => core.Tool.draw,
    CanvasTool.highlight => core.Tool.highlight,
    CanvasTool.erasePart => core.Tool.erasePart,
    CanvasTool.eraseStroke => core.Tool.eraseStroke,
    CanvasTool.select => core.Tool.select,
    CanvasTool.shape => core.Tool.shape,
    CanvasTool.text => core.Tool.text,
  };
}

extension AppTool on core.Tool {
  CanvasTool get app => switch (this) {
    core.Tool.draw => CanvasTool.draw,
    core.Tool.highlight => CanvasTool.highlight,
    core.Tool.erasePart => CanvasTool.erasePart,
    core.Tool.eraseStroke => CanvasTool.eraseStroke,
    core.Tool.select => CanvasTool.select,
    core.Tool.shape => CanvasTool.shape,
    core.Tool.text => CanvasTool.text,
  };
}

extension BridgeFloatingState on FloatingImageState {
  core.FloatingState get bridge => switch (this) {
    FloatingImageState.open => core.FloatingState.open,
    FloatingImageState.minimized => core.FloatingState.minimized,
    FloatingImageState.closed => core.FloatingState.closed,
  };
}

extension AppFloatingState on core.FloatingState {
  FloatingImageState get app => switch (this) {
    core.FloatingState.open => FloatingImageState.open,
    core.FloatingState.minimized => FloatingImageState.minimized,
    core.FloatingState.closed => FloatingImageState.closed,
  };
}

extension BridgeLayerStep on ImageLayerStep {
  core.LayerStep get bridge => switch (this) {
    ImageLayerStep.up => core.LayerStep.up,
    ImageLayerStep.down => core.LayerStep.down,
    ImageLayerStep.top => core.LayerStep.top,
    ImageLayerStep.bottom => core.LayerStep.bottom,
  };
}

extension AppLayerStep on core.LayerStep {
  ImageLayerStep get app => switch (this) {
    core.LayerStep.up => ImageLayerStep.up,
    core.LayerStep.down => ImageLayerStep.down,
    core.LayerStep.top => ImageLayerStep.top,
    core.LayerStep.bottom => ImageLayerStep.bottom,
  };
}

extension BridgeCorner on SelectionCorner {
  core.Corner get bridge => switch (this) {
    SelectionCorner.shape => core.Corner.shape,
    SelectionCorner.size => core.Corner.size,
  };
}

extension BridgeSelectMode on CanvasSelectMode {
  core.SelectMode get bridge => switch (this) {
    CanvasSelectMode.lasso => core.SelectMode.lasso,
    CanvasSelectMode.rectangle => core.SelectMode.rectangle,
  };
}

extension AppSelectMode on core.SelectMode {
  CanvasSelectMode get app => switch (this) {
    core.SelectMode.lasso => CanvasSelectMode.lasso,
    core.SelectMode.rectangle => CanvasSelectMode.rectangle,
  };
}

extension BridgeShape on CanvasShape {
  core.ShapeKind get bridge => switch (this) {
    CanvasShape.line => core.ShapeKind.line,
    CanvasShape.arrow => core.ShapeKind.arrow,
    CanvasShape.rectangle => core.ShapeKind.rectangle,
    CanvasShape.ellipse => core.ShapeKind.ellipse,
  };
}

extension AppShape on core.ShapeKind {
  CanvasShape get app => switch (this) {
    core.ShapeKind.line => CanvasShape.line,
    core.ShapeKind.arrow => CanvasShape.arrow,
    core.ShapeKind.rectangle => CanvasShape.rectangle,
    core.ShapeKind.ellipse => CanvasShape.ellipse,
  };
}
