import 'dart:typed_data';

import 'map_requests.dart';
import 'pdf_layout.dart';
import 'pdf_marks.dart';
import 'pdf_pages.dart';
import 'values.dart';

abstract interface class CanvasEngine {
  void pointerDown(PointerSample sample);
  void startPull(PointerSample sample, SelectionCorner corner);
  void pointerMove(PointerSample sample);
  void pointerUp(int pointer, int timeUs);
  void finishStroke();
  void cancelStroke();
  bool straightenStroke();
  void pan(double dx, double dy, {double? pullFraction});
  void zoomAt(double x, double y, double factor);

  BigInt navigationRevision();

  void setTool(CanvasTool tool);
  void setSelectMode(CanvasSelectMode mode);
  void setShape(CanvasShape shape, {required bool dashed, required int fillOpacity});
  void setShapeExact(bool exact);
  void setSmoothing(double strength);
  void setPrediction(bool on);
  void setPenStyle(BrushStyle style, {required PenKind kind});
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
  bool takeBackDot(double x, double y);
  bool canRedo();
  void undo();
  void redo();

  void home();
  void fitAll();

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

  bool goToEmbed(int id, double width, double height, double dx, double dy);
  bool setFloatingEmbedState(int id, FloatingImageState state);
  bool floatEmbed(int id);

  int? addMindMap(BigInt revision, String name, {(double, double)? at, NewMapLayout layout = NewMapLayout.twoSided});

  bool setAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth);
  bool moveAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth);
  bool resizeAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth);
  bool clearAssistantPin(BigInt revision);
  bool revealAssistantPin(BigInt revision);
  bool pinEmbed(int id, List<double> shown, {double? width});
  bool pinWeb(int id, List<double> shown, Uint8List png, {double? width});
  int? cloneEmbed(int id);
  int? addPdf(String name, {required String link, required bool original, required List<PdfPages> pages,
      required List<double> rect});
  bool setPdfView(int id, PdfPlace place);
  int? addWeb(String name, String address, List<double> rect);
  bool setWebAddress(int id, String address);
  bool renewWeb(int id, String address, Uint8List png);
  bool changePdfMarks(int id, {required List<int> remove, required List<AddPdfMark> add});
  bool relinkPdf(int id, {required String link, required bool original});
  bool keepPdfMarksInCanvas(int id, {required bool stay});
  int recordOutsideChange();
  List<({int step, bool redone})> takeOutsideSteps();
  bool startText(double x, double y);
  int? addText(TextContent content, {required double width, required double height});
  bool setTextBackground(int id, int? background);

  bool? changeText(int id, TextContent content, {required double width, required double height});
  void keepTyped(int? id, TextContent content, {required double width, required double height});
  int? addTypedPage(String name, String text, List<int> images, {double? paperWidthMm, double? paperHeightMm,
      required double x, required double y, required double width, required double height});
  bool? changeTypedPage(int id, String text, List<int> images, {required double width, required double height});
  void keepTypedPage(int id, String text, List<int> images, {required double width, required double height});
  bool? convertTextToPage(int id, {required double width, required double height});
  bool deleteEmbed(int id);
  bool renameEmbed(int id, String name);
  bool copyFloatingEmbed(int id, {required bool cut});

  bool moveFloatingEmbed(int id, List<double> rect, {double? width, required bool commit});
  bool resizePinnedEmbed(int id, List<double> rect, {required double width, required bool commit});
  bool reorderEmbed(int id, ImageLayerStep step);
  bool reorderSelection(ImageLayerStep step);

  int addPage({required bool afterActive});
  bool duplicatePage(int index);
  bool movePage(int from, int to);

  String? deletePage(int index);
  int pageCount();

  String? saveBookmark(String name);

  String? renameBookmark(int index, String name);
  bool deleteBookmark(int index);
}

abstract interface class MapEngine {
  BigInt canvasGeneration();
  BigInt? sourceRevision(int id);
  List<MapRow>? mapBranch(MapTopicRef branch);
  MapCheck checkMap(BigInt generation, MapTopicRef? branch, List<MapStep> steps, MapSpace space);
  MapCheck checkMapBranch(BigInt generation, MapTopicRef branch, MapBranchStep step);
}

abstract interface class CanvasStore {
  Future<void> save();
}
