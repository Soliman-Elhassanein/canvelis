import 'dart:math';
import 'dart:typed_data';

import 'autosave.dart';
import 'map_requests.dart' show NewMapLayout;
import 'pdf_layout.dart';
import 'pdf_marks.dart';
import 'pdf_pages.dart';
import 'ports.dart';
import 'values.dart';

class CanvasController {
  CanvasController(this._engine, {this._autosave});

  final CanvasEngine _engine;

  Autosave? _autosave;

  void replaceAutosave(Autosave? next) => _autosave = next;

  CanvasTool _tool = CanvasTool.draw;
  bool _handSelected = false;
  bool? _shapeExact;
  bool _restyleMerge = false;

  CanvasTool get tool => _tool;
  bool get handSelected => _handSelected;

  void edited() => _autosave?.edited();
  void typed() => _autosave?.typed();

  void pointerDown(PointerSample sample) => _engine.pointerDown(sample);
  void startPull(PointerSample sample, SelectionCorner corner) => _engine.startPull(sample, corner);
  void pointerMove(PointerSample sample) => _engine.pointerMove(sample);
  void pointerUp(int pointer, int timeUs) => _engine.pointerUp(pointer, timeUs);
  void endPull(int pointer, int timeUs) => _onSelection(() => _engine.pointerUp(pointer, timeUs));
  void finishStroke() => _engine.finishStroke();
  void cancelStroke() => _engine.cancelStroke();
  bool straightenStroke() => _engine.straightenStroke();
  void pan(double dx, double dy, {double? pullFraction}) => _engine.pan(dx, dy, pullFraction: pullFraction);
  void zoomAt(double x, double y, double factor) => _engine.zoomAt(x, y, factor);

  BigInt get navigationRevision => _engine.navigationRevision();

  bool get unsaved => _autosave?.dirty ?? false;

  Future<void> flush() => _autosave?.flush() ?? Future.value();

  Future<bool> saveBeforeLeaving(
    Future<UnsavedLeaveAction?> Function() ask, {
    required void Function(Object error, StackTrace stack, {required bool retry}) failed,
  }) async {
    Future<void> save({required bool retry}) async {
      try {
        await flush();
      } catch (error, stack) {
        failed(error, stack, retry: retry);
      }
    }

    await save(retry: false);
    while (unsaved) {
      switch (await ask()) {
        case null:
          return false;
        case UnsavedLeaveAction.leave:
          return true;
        case UnsavedLeaveAction.retry:
          await save(retry: true);
      }
    }
    return true;
  }

  void start(CanvasSelectMode selectMode) {
    _engine.setTool(_tool);
    _engine.setSelectMode(selectMode);
  }

  void activateTool(CanvasTool? tool) {
    if (tool == null) {
      _engine.clearSelection();
    } else {
      _engine.setTool(tool);
      _tool = tool;
    }
    _handSelected = tool == null;
  }

  void setSelectMode(CanvasSelectMode mode) => _engine.setSelectMode(mode);

  void setShape(CanvasShape shape, {required bool dashed, required int fillOpacity}) => _engine.setShape(shape, dashed: dashed, fillOpacity: fillOpacity);

  void setShapeExact(bool exact) {
    if (exact == _shapeExact) return;
    _shapeExact = exact;
    _engine.setShapeExact(exact);
  }

  void applyBrushes({PenKind kind = PenKind.fountain, required BrushStyle pen, required BrushStyle highlighter}) {
    _engine.setPenStyle(pen, kind: kind);
    _engine.setHighlighterStyle(highlighter);
  }

  void applyStrokeFeel({required double smoothing, required bool prediction, required bool nativeInk}) {
    _engine.setSmoothing(smoothing);
    applyPrediction(prediction, nativeInk: nativeInk);
  }

  void applyPrediction(bool prediction, {required bool nativeInk}) => _engine.setPrediction(prediction && !nativeInk);

  int get selectionCount => _engine.selectionCount();

  bool get canPaste => _engine.canPaste();

  void clearSelection() => _engine.clearSelection();

  bool _onSelection(void Function() command) {
    if (_engine.selectionCount() == 0) return false;
    command();
    edited();
    return true;
  }

  bool copySelection() => _engine.selectionCount() != 0 && _engine.copySelection();

  int cutSelection() {
    final selected = _engine.selectionCount();
    _onSelection(_engine.cutSelection);
    return selected;
  }

  int deleteSelection() {
    final selected = _engine.selectionCount();
    _onSelection(_engine.deleteSelection);
    return selected;
  }

  bool cloneSelection() => _onSelection(_engine.cloneSelection);

  bool nudgeSelection(double dx, double dy) => _onSelection(() => _engine.nudgeSelection(dx, dy));

  bool resizeSelection(double px) => _onSelection(() => _engine.resizeSelectionStep(px));

  void beginRestyle() => _restyleMerge = false;

  void restyleSelection({required bool highlighter, int? color, double? widthPx}) {
    _engine.restyleSelection(highlighter: highlighter, color: color, widthPx: widthPx, merge: _restyleMerge);
    _restyleMerge = true;
    edited();
  }

  void paste(double x, double y) {
    _engine.paste(x, y);
    edited();
  }

  bool get canUndo => _engine.canUndo();
  bool get canRedo => _engine.canRedo();

  bool undo() {
    if (!_engine.canUndo()) return false;
    _engine.undo();
    edited();
    return true;
  }

  bool takeBackDot(double x, double y) => _editedIf(_engine.takeBackDot(x, y));

  bool redo() {
    if (!_engine.canRedo()) return false;
    _engine.redo();
    edited();
    return true;
  }

  bool _editedIf(bool changed) {
    if (changed) edited();
    return changed;
  }

  bool home() {
    _engine.home();
    return _editedIf(true);
  }

  bool fitAll() {
    _engine.fitAll();
    return _editedIf(true);
  }

  bool fitPage({required bool pages, required int activePage}) => pages && _editedIf(_engine.jumpToPage(activePage, 1));

  bool fitWidth({required bool pages, required int activePage}) => pages && _editedIf(_engine.jumpToPage(activePage, 2));

  bool stepPage(int delta, {required bool pages, required int activePage, required int pageCount}) {
    if (!pages || pageCount <= 1) return false;
    final target = (activePage + delta).clamp(0, pageCount - 1);
    if (target == activePage) return false;
    return _editedIf(_engine.jumpToPage(target, 1));
  }

  bool jumpToPage(int page) => _editedIf(_engine.jumpToPage(page, 0));

  bool zoomStep(double factor) => _editedIf(_engine.zoomStep(factor));

  bool zoomTo(double log10, {required bool keepHistory}) =>
      _editedIf(_engine.setZoomLog10(log10, keepHistory: keepHistory));

  bool jumpToBookmark(int index) => _editedIf(_engine.jumpToBookmark(index));

  bool get canViewBack => _engine.canViewBack();

  bool viewBack() => _editedIf(_engine.viewBack());

  void beginMinimap(double aspect) => _engine.minimapBeginNavigation(aspect);

  void jumpMinimap(double nx, double ny) {
    _engine.minimapJumpNormalized(nx, ny);
    edited();
  }

  void endMinimap() => _engine.minimapEndNavigation();

  void selectImages(List<int> ids) {
    _engine.selectEmbeds(ids);
    edited();
  }

  bool goToImage(int id, double width, double height, double dx, double dy) =>
      _editedIf(_engine.goToEmbed(id, width, height, dx, dy));

  bool setRecorderVisible(int id, bool visible) =>
      _engine.setFloatingEmbedState(id, visible ? FloatingImageState.open : FloatingImageState.minimized);

  bool setFloatingState(int id, FloatingImageState state, {Iterable<int> othersOpen = const []}) {
    if (!_engine.setFloatingEmbedState(id, state)) return false;
    if (state == FloatingImageState.open) _minimizeAllBut(id, othersOpen);
    edited();
    return true;
  }

  void keepOneFloatingOpen(int keep, Iterable<int> open) {
    _minimizeAllBut(keep, open);
    edited();
  }

  void _minimizeAllBut(int keep, Iterable<int> open) {
    for (final id in open) {
      if (id != keep) _engine.setFloatingEmbedState(id, FloatingImageState.minimized);
    }
  }

  bool floatImage(int id) => _editedIf(_engine.floatEmbed(id));

  int? addMindMap(BigInt revision, String name, {(double, double)? at, NewMapLayout layout = NewMapLayout.twoSided}) {
    final id = _engine.addMindMap(revision, name, at: at, layout: layout);
    if (id != null) edited();
    return id;
  }

  bool setAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      _editedIf(_engine.setAssistantPin(revision, shown, logicalWidth));

  bool moveAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      _editedIf(_engine.moveAssistantPin(revision, shown, logicalWidth));

  bool resizeAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      _editedIf(_engine.resizeAssistantPin(revision, shown, logicalWidth));

  bool clearAssistantPin(BigInt revision) => _editedIf(_engine.clearAssistantPin(revision));

  bool revealAssistantPin(BigInt revision) => _engine.revealAssistantPin(revision);

  bool pinImage(int id, List<double> shown, {double? width}) => _pinned(id, _engine.pinEmbed(id, shown, width: width));

  bool pinWeb(int id, List<double> shown, Uint8List png, {double? width}) =>
      _pinned(id, _engine.pinWeb(id, shown, png, width: width));

  bool _pinned(int id, bool pinned) {
    if (!pinned) return false;
    if (_tool == CanvasTool.select) _engine.selectEmbeds([id]);
    edited();
    return true;
  }

  int? cloneImage(int id) {
    final copy = _engine.cloneEmbed(id);
    if (copy != null) edited();
    return copy;
  }

  int? addPdf(String name, {required String link, required bool original, required List<PdfPages> pages,
      required List<double> rect}) {
    final id = _engine.addPdf(name, link: link, original: original, pages: pages, rect: rect);
    if (id != null) edited();
    return id;
  }

  int? addWeb(String name, String address, List<double> rect) {
    final id = _engine.addWeb(name, address, rect);
    if (id != null) edited();
    return id;
  }

  bool renewWeb(int id, String address, Uint8List png) => _editedIf(_engine.renewWeb(id, address, png));

  bool setWebAddress(int id, String address) => _editedIf(_engine.setWebAddress(id, address));

  bool setPdfView(int id, PdfPlace place) => _editedIf(_engine.setPdfView(id, place));

  bool changePdfMarks(int id, {required List<int> remove, required List<AddPdfMark> add}) =>
      _editedIf(_engine.changePdfMarks(id, remove: remove, add: add));

  bool relinkPdf(int id, {required String link, required bool original}) =>
      _editedIf(_engine.relinkPdf(id, link: link, original: original));

  void keepPdfMarksInCanvas(int id, {required bool stay}) => _editedIf(_engine.keepPdfMarksInCanvas(id, stay: stay));

  int recordOutsideChange() => _engine.recordOutsideChange();

  List<({int step, bool redone})> takeOutsideSteps() => _engine.takeOutsideSteps();

  bool renameImage(int id, String name) => _editedIf(_engine.renameEmbed(id, name));

  bool startText(double x, double y) => _engine.startText(x, y);

  int? addText(TextContent content, {required double width, required double height}) {
    final id = _engine.addText(content, width: width, height: height);
    if (id != null) edited();
    return id;
  }

  bool setTextBackground(int id, int? background) => _editedIf(_engine.setTextBackground(id, background));

  bool? changeText(int id, TextContent content, {required double width, required double height}) {
    final changed = _engine.changeText(id, content, width: width, height: height);
    if (changed ?? false) edited();
    return changed;
  }

  void keepTyped(int? id, TextContent content, {required double width, required double height}) =>
      _engine.keepTyped(id, content, width: width, height: height);

  int? addTypedPage(String name, String text, List<int> images, {double? paperWidthMm, double? paperHeightMm,
      required double x, required double y, required double width, required double height}) {
    final id = _engine.addTypedPage(name, text, images, paperWidthMm: paperWidthMm, paperHeightMm: paperHeightMm,
        x: x, y: y, width: width, height: height);
    if (id != null) edited();
    return id;
  }

  bool? changeTypedPage(int id, String text, List<int> images, {required double width, required double height}) {
    final changed = _engine.changeTypedPage(id, text, images, width: width, height: height);
    if (changed ?? false) edited();
    return changed;
  }

  void keepTypedPage(int id, String text, List<int> images, {required double width, required double height}) =>
      _engine.keepTypedPage(id, text, images, width: width, height: height);

  bool? convertTextToPage(int id, {required double width, required double height}) {
    final changed = _engine.convertTextToPage(id, width: width, height: height);
    if (changed ?? false) edited();
    return changed;
  }

  bool deleteImage(int id) => _editedIf(_engine.deleteEmbed(id));

  bool copyImage(int id, {required bool cut}) {
    final copied = _engine.copyFloatingEmbed(id, cut: cut);
    if (copied && cut) edited();
    return copied;
  }

  void moveImage(int id, List<double> rect, {double? width, required bool commit}) {
    _engine.moveFloatingEmbed(id, rect, width: width, commit: commit);
    if (commit) edited();
  }

  void resizePinned(int id, List<double> rect, {required double width, required bool commit}) {
    if (_engine.resizePinnedEmbed(id, rect, width: width, commit: commit) && commit) edited();
  }

  bool reorderImage(int id, ImageLayerStep step) => _editedIf(_engine.reorderEmbed(id, step));
  bool reorderSelection(ImageLayerStep step) => _editedIf(_engine.reorderSelection(step));

  void appendPage() {
    _engine.jumpToPage(_engine.addPage(afterActive: false), 0);
    edited();
  }

  void insertPage({required bool afterActive}) {
    _engine.jumpToPage(_engine.addPage(afterActive: afterActive), 1);
    edited();
  }

  void insertPageAfter(int index) {
    _engine.jumpToPage(index, 0);
    _engine.jumpToPage(_engine.addPage(afterActive: true), 1);
    edited();
  }

  void duplicatePage(int index) {
    if (_engine.duplicatePage(index)) _engine.jumpToPage(min(index + 1, _engine.pageCount() - 1), 1);
    edited();
  }

  void movePage(int index, int to, {required int pageCount}) {
    if (to >= 0 && to < pageCount && _engine.movePage(index, to)) _engine.jumpToPage(to, 0);
    edited();
  }

  String? deletePage(int index) {
    final error = _engine.deletePage(index);
    if (error == null) edited();
    return error;
  }

  bool showPage(int index, {required int pageCount, int fitMode = 1}) {
    if (index < 0 || index >= pageCount) return false;
    _engine.jumpToPage(index, fitMode);
    edited();
    return true;
  }

  String? saveBookmark(String name) => _unlessError(_engine.saveBookmark(name));

  String? renameBookmark(int index, String name) => _unlessError(_engine.renameBookmark(index, name));

  bool deleteBookmark(int index) => _editedIf(_engine.deleteBookmark(index));

  String? _unlessError(String? error) {
    if (error == null) edited();
    return error;
  }
}
