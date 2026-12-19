import 'values.dart';

/// The canvas engine the controller drives: one method per engine call, no decisions.
abstract interface class CanvasEngine {
  void pointerDown(PointerSample sample);
  void pointerMove(PointerSample sample);
  void pointerUp(int pointer, int timeUs);
  void finishStroke();
  void cancelStroke();
  void pan(double dx, double dy);
  void zoomAt(double x, double y, double factor);

  /// Changes whenever the camera moves.
  BigInt navigationRevision();

  void setTool(CanvasTool tool);
  void setSelectMode(CanvasSelectMode mode);
  void setSmoothing(double strength);
  void setPrediction(bool on);
  void setPenStyle(BrushStyle style);
  void setHighlighterStyle(BrushStyle style);

  int selectionCount();
  void clearSelection();
  bool copySelection();
  void cutSelection();
  void cloneSelection();
  void deleteSelection();
  void nudgeSelection(double dx, double dy);
  void resizeSelectionStep(double px);
  void restyleSelection({required bool highlighter, int? color, double? widthPx, required bool merge});
  bool canPaste();
  void paste(double x, double y);

  bool canUndo();
  bool canRedo();
  void undo();
  void redo();

  void home();
  void fitAll();

  /// Fit mode 0 keeps the zoom, 1 fits the page, 2 fits its width. False when nothing moved.
  bool jumpToPage(int index, int fitMode);
  bool zoomStep(double factor);
  bool setZoomLog10(double targetLog10, {required bool keepHistory});
  bool jumpToBookmark(int index);
  bool viewBack();
  bool canViewBack();
  void minimapBeginNavigation(double aspect);
  void minimapJumpNormalized(double nx, double ny);
  void minimapEndNavigation();

  void selectEmbeds(List<int> ids);

  /// Shows a pinned image in an area [width] by [height] whose center is [dx], [dy] from the
  /// screen's. False when it could not.
  bool goToEmbed(int id, double width, double height, double dx, double dy);
  bool setFloatingEmbedState(int id, FloatingImageState state);
  bool floatEmbed(int id);

  /// [shown] is where the floating image is on screen: left, top, width and height.
  bool pinEmbed(int id, List<double> shown);
  int? cloneEmbed(int id);
  bool deleteEmbed(int id);
  bool copyFloatingEmbed(int id, {required bool cut});

  /// [rect] is left, top, width and height on screen; [commit] ends the move.
  bool moveFloatingEmbed(int id, List<double> rect, {required bool commit});
  bool reorderEmbed(int id, ImageLayerStep step);

  int addPage({required bool afterActive});
  bool duplicatePage(int index);
  bool movePage(int from, int to);

  /// Null when the page was deleted, else why it was not.
  String? deletePage(int index);
  int pageCount();

  /// Null when the bookmark was saved, else why it was not.
  String? saveBookmark(String name);

  /// Null when the bookmark was renamed, else why it was not.
  String? renameBookmark(int index, String name);
  bool deleteBookmark(int index);
}

/// Where the open canvas is saved.
abstract interface class CanvasStore {
  /// Writes the canvas as it is now; throws when it was not saved.
  Future<void> save();
}
