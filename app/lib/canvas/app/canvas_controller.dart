import 'dart:math';

import 'autosave.dart';
import 'ports.dart';
import 'values.dart';

/// The canvas screen's editing decisions: which engine calls a command makes, in which order, and
/// which commands count as edits for [Autosave]. Widgets call it; it calls [CanvasEngine].
class CanvasController {
  CanvasController(this._engine, {this._autosave});

  final CanvasEngine _engine;

  /// Null when edits are not saved, such as after the saved canvas failed to open.
  final Autosave? _autosave;

  CanvasTool _tool = CanvasTool.draw;
  bool _handSelected = false;
  bool _restyleMerge = false;

  /// The last tool picked; it stays while the hand is in use.
  CanvasTool get tool => _tool;
  bool get handSelected => _handSelected;

  /// A completed edit or view change happened: queued input reached the engine, or an edit made
  /// outside the controller.
  void edited() => _autosave?.edited();

  void pointerDown(PointerSample sample) => _engine.pointerDown(sample);
  void pointerMove(PointerSample sample) => _engine.pointerMove(sample);
  void pointerUp(int pointer, int timeUs) => _engine.pointerUp(pointer, timeUs);
  void finishStroke() => _engine.finishStroke();
  void cancelStroke() => _engine.cancelStroke();
  void pan(double dx, double dy) => _engine.pan(dx, dy);
  void zoomAt(double x, double y, double factor) => _engine.zoomAt(x, y, factor);

  /// Changes whenever the camera moves.
  BigInt get navigationRevision => _engine.navigationRevision();

  /// Edits that are not saved yet: a save is pending or the last one failed.
  bool get unsaved => _autosave?.dirty ?? false;

  /// Saves pending edits now.
  Future<void> flush() => _autosave?.flush() ?? Future.value();

  /// Saves before the canvas closes. While edits stay unsaved, [ask] decides: try the save again,
  /// leave without it, or null to stay. A save that throws goes to [failed] and leaves the edits
  /// unsaved, so [ask] still decides. True when the canvas may close.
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

  /// Hands the engine the tool and select mode the screen opens with.
  void start(CanvasSelectMode selectMode) {
    _engine.setTool(_tool);
    _engine.setSelectMode(selectMode);
  }

  /// Picks [tool], or the hand when null, which drops the selection instead.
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

  void applyBrushes({required BrushStyle pen, required BrushStyle highlighter}) {
    _engine.setPenStyle(pen);
    _engine.setHighlighterStyle(highlighter);
  }

  /// Smoothing and prediction of the brush in use.
  void applyStrokeFeel({required double smoothing, required bool prediction, required bool nativeInk}) {
    _engine.setSmoothing(smoothing);
    applyPrediction(prediction, nativeInk: nativeInk);
  }

  /// The native ink layer predicts on its own, so the engine predicts only without it.
  void applyPrediction(bool prediction, {required bool nativeInk}) => _engine.setPrediction(prediction && !nativeInk);

  int get selectionCount => _engine.selectionCount();

  /// The canvas clipboard holds something to paste.
  bool get canPaste => _engine.canPaste();

  void clearSelection() => _engine.clearSelection();

  bool _onSelection(void Function() command) {
    if (_engine.selectionCount() == 0) return false;
    command();
    edited();
    return true;
  }

  /// False when nothing was selected or the engine copied nothing.
  bool copySelection() => _engine.selectionCount() != 0 && _engine.copySelection();

  /// Returns how many items were selected before the cut; 0 means nothing happened.
  int cutSelection() {
    final selected = _engine.selectionCount();
    _onSelection(_engine.cutSelection);
    return selected;
  }

  /// Returns how many items were selected before the delete; 0 means nothing happened.
  int deleteSelection() {
    final selected = _engine.selectionCount();
    _onSelection(_engine.deleteSelection);
    return selected;
  }

  bool cloneSelection() => _onSelection(_engine.cloneSelection);

  bool nudgeSelection(double dx, double dy) => _onSelection(() => _engine.nudgeSelection(dx, dy));

  bool resizeSelection(double px) => _onSelection(() => _engine.resizeSelectionStep(px));

  /// Restyles made after this, until the next call, share one undo step.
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

  bool redo() {
    if (!_engine.canRedo()) return false;
    _engine.redo();
    edited();
    return true;
  }

  /// Counts [changed] as an edit when true, and returns it.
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

  /// Fits the active page on a canvas of pages; false on an endless canvas.
  bool fitPage({required bool pages, required int activePage}) => pages && _editedIf(_engine.jumpToPage(activePage, 1));

  bool fitWidth({required bool pages, required int activePage}) => pages && _editedIf(_engine.jumpToPage(activePage, 2));

  /// Fits the page [delta] pages away, kept within the canvas; false when that is the active page.
  bool stepPage(int delta, {required bool pages, required int activePage, required int pageCount}) {
    if (!pages || pageCount <= 1) return false;
    final target = (activePage + delta).clamp(0, pageCount - 1);
    if (target == activePage) return false;
    return _editedIf(_engine.jumpToPage(target, 1));
  }

  /// Goes to [page] at the current zoom.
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

  /// Selects the images just added.
  void selectImages(List<int> ids) {
    _engine.selectEmbeds(ids);
    edited();
  }

  /// Shows a pinned image in an area [width] by [height] whose center is [dx], [dy] from the
  /// screen's.
  bool goToImage(int id, double width, double height, double dx, double dy) =>
      _editedIf(_engine.goToEmbed(id, width, height, dx, dy));

  /// Opens, minimizes or closes a floating image. Opening one minimizes the open ones in
  /// [othersOpen], for screens that show one at a time.
  bool setFloatingState(int id, FloatingImageState state, {Iterable<int> othersOpen = const []}) {
    if (!_engine.setFloatingEmbedState(id, state)) return false;
    if (state == FloatingImageState.open) _minimizeAllBut(id, othersOpen);
    edited();
    return true;
  }

  /// Minimizes every image in [open] but [keep], for screens that show one at a time.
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

  /// Pins a floating image where it shows, [shown] being left, top, width and height on screen.
  /// With the Select tool in use, the pinned image is selected.
  bool pinImage(int id, List<double> shown) {
    if (!_engine.pinEmbed(id, shown)) return false;
    if (_tool == CanvasTool.select) _engine.selectEmbeds([id]);
    edited();
    return true;
  }

  /// The id of the floating copy, or null when nothing was cloned.
  int? cloneImage(int id) {
    final copy = _engine.cloneEmbed(id);
    if (copy != null) edited();
    return copy;
  }

  bool deleteImage(int id) => _editedIf(_engine.deleteEmbed(id));

  /// Copies a floating image; a cut also removes it.
  bool copyImage(int id, {required bool cut}) {
    final copied = _engine.copyFloatingEmbed(id, cut: cut);
    if (copied && cut) edited();
    return copied;
  }

  /// Moves a floating image to [rect], left, top, width and height on screen; [commit] ends the move.
  void moveImage(int id, List<double> rect, {required bool commit}) {
    _engine.moveFloatingEmbed(id, rect, commit: commit);
    if (commit) edited();
  }

  bool reorderImage(int id, ImageLayerStep step) => _editedIf(_engine.reorderEmbed(id, step));

  /// Adds a page after the last one and goes to it at the current zoom.
  void appendPage() {
    _engine.jumpToPage(_engine.addPage(afterActive: false), 0);
    edited();
  }

  /// Adds a page at the end, or after the active one, and fits it.
  void insertPage({required bool afterActive}) {
    _engine.jumpToPage(_engine.addPage(afterActive: afterActive), 1);
    edited();
  }

  /// Adds a page after [index] and fits it.
  void insertPageAfter(int index) {
    _engine.jumpToPage(index, 0);
    _engine.jumpToPage(_engine.addPage(afterActive: true), 1);
    edited();
  }

  /// Fits the copy of [index], which follows it.
  void duplicatePage(int index) {
    if (_engine.duplicatePage(index)) _engine.jumpToPage(min(index + 1, _engine.pageCount() - 1), 1);
    edited();
  }

  /// Moves page [index] to [to] and goes there at the current zoom, when [to] is one of the
  /// [pageCount] pages.
  void movePage(int index, int to, {required int pageCount}) {
    if (to >= 0 && to < pageCount && _engine.movePage(index, to)) _engine.jumpToPage(to, 0);
    edited();
  }

  /// Null when the page was deleted, else why it was not.
  String? deletePage(int index) {
    final error = _engine.deletePage(index);
    if (error == null) edited();
    return error;
  }

  /// Goes to page [index] of [pageCount] with [fitMode]: 0 keeps the zoom, 1 fits the page, 2 its
  /// width. False when there is no such page.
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
