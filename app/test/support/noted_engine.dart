import 'dart:typed_data';

import 'package:canvelis/canvas/app/map_requests.dart' show NewMapLayout;
import 'package:canvelis/canvas/app/pdf_layout.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:canvelis/canvas/app/ports.dart';
import 'package:canvelis/canvas/app/values.dart';

abstract class NotedEngine implements CanvasEngine {
  T answer<T>(String call, T Function(CanvasEngine engine) run, {bool query = false});

  int pointerLabel(int pointer) => pointer;

  String _sample(PointerSample s) => '${pointerLabel(s.pointer)}, ${s.x}, ${s.y}, ${s.pressure}, ${s.timeUs}';

  @override
  void pointerDown(PointerSample sample) => answer('pointerDown(${_sample(sample)})', (e) => e.pointerDown(sample));

  @override
  void startPull(PointerSample sample, SelectionCorner corner) =>
      answer('startPull(${_sample(sample)}, ${corner.name})', (e) => e.startPull(sample, corner));

  @override
  void pointerMove(PointerSample sample) => answer('pointerMove(${_sample(sample)})', (e) => e.pointerMove(sample));

  @override
  void pointerUp(int pointer, int timeUs) =>
      answer('pointerUp(${pointerLabel(pointer)}, $timeUs)', (e) => e.pointerUp(pointer, timeUs));

  @override
  void finishStroke() => answer('finishStroke()', (e) => e.finishStroke());

  @override
  void cancelStroke() => answer('cancelStroke()', (e) => e.cancelStroke());

  @override
  bool straightenStroke() => answer('straightenStroke()', (e) => e.straightenStroke());

  @override
  void pan(double dx, double dy, {double? pullFraction}) => answer('pan($dx, $dy)', (e) => e.pan(dx, dy, pullFraction: pullFraction));

  @override
  void zoomAt(double x, double y, double factor) => answer('zoomAt($x, $y, $factor)', (e) => e.zoomAt(x, y, factor));

  @override
  BigInt navigationRevision() => answer('navigationRevision()', (e) => e.navigationRevision(), query: true);

  @override
  void setTool(CanvasTool tool) => answer('setTool(${tool.name})', (e) => e.setTool(tool));

  @override
  void setSelectMode(CanvasSelectMode mode) => answer('setSelectMode(${mode.name})', (e) => e.setSelectMode(mode));

  @override
  void setShape(CanvasShape shape, {required bool dashed, required int fillOpacity}) => answer('setShape(${shape.name})', (e) => e.setShape(shape, dashed: dashed, fillOpacity: fillOpacity));

  @override
  void setShapeExact(bool exact) => answer('setShapeExact($exact)', (e) => e.setShapeExact(exact));

  @override
  void setSmoothing(double strength) => answer('setSmoothing($strength)', (e) => e.setSmoothing(strength));

  @override
  void setPrediction(bool on) => answer('setPrediction($on)', (e) => e.setPrediction(on));

  @override
  void setPenStyle(BrushStyle style, {required PenKind kind}) =>
      answer('setPenStyle(${style.color}, ${style.widthPx})', (e) => e.setPenStyle(style, kind: kind));

  @override
  void setHighlighterStyle(BrushStyle style) =>
      answer('setHighlighterStyle(${style.color}, ${style.widthPx})', (e) => e.setHighlighterStyle(style));

  @override
  int selectionCount() => answer('selectionCount()', (e) => e.selectionCount(), query: true);

  @override
  void clearSelection() => answer('clearSelection()', (e) => e.clearSelection());

  @override
  bool copySelection() => answer('copySelection()', (e) => e.copySelection());

  @override
  void cutSelection() => answer('cutSelection()', (e) => e.cutSelection());

  @override
  void cloneSelection() => answer('cloneSelection()', (e) => e.cloneSelection());

  @override
  void deleteSelection() => answer('deleteSelection()', (e) => e.deleteSelection());

  @override
  void nudgeSelection(double dx, double dy) => answer('nudgeSelection($dx, $dy)', (e) => e.nudgeSelection(dx, dy));

  @override
  void resizeSelectionStep(double px) => answer('resizeSelectionStep($px)', (e) => e.resizeSelectionStep(px));

  @override
  void restyleSelection({required bool highlighter, int? color, double? widthPx, required bool merge}) =>
      answer('restyleSelection($highlighter, $color, $widthPx, $merge)',
          (e) => e.restyleSelection(highlighter: highlighter, color: color, widthPx: widthPx, merge: merge));

  @override
  bool canPaste() => answer('canPaste()', (e) => e.canPaste(), query: true);

  @override
  void paste(double x, double y) => answer('paste($x, $y)', (e) => e.paste(x, y));

  @override
  bool canUndo() => answer('canUndo()', (e) => e.canUndo(), query: true);

  @override
  bool takeBackDot(double x, double y) => answer('takeBackDot($x, $y)', (e) => e.takeBackDot(x, y));

  @override
  bool canRedo() => answer('canRedo()', (e) => e.canRedo(), query: true);

  @override
  void undo() => answer('undo()', (e) => e.undo());

  @override
  void redo() => answer('redo()', (e) => e.redo());

  @override
  void home() => answer('home()', (e) => e.home());

  @override
  void fitAll() => answer('fitAll()', (e) => e.fitAll());

  @override
  bool jumpToPage(int index, int fitMode) =>
      answer('jumpToPage($index, $fitMode)', (e) => e.jumpToPage(index, fitMode));

  @override
  bool zoomStep(double factor) => answer('zoomStep($factor)', (e) => e.zoomStep(factor));

  @override
  bool setZoomLog10(double targetLog10, {required bool keepHistory}) =>
      answer('setZoomLog10($targetLog10, $keepHistory)', (e) => e.setZoomLog10(targetLog10, keepHistory: keepHistory));

  @override
  bool jumpToBookmark(int index) => answer('jumpToBookmark($index)', (e) => e.jumpToBookmark(index));

  @override
  bool viewBack() => answer('viewBack()', (e) => e.viewBack());

  @override
  bool canViewBack() => answer('canViewBack()', (e) => e.canViewBack(), query: true);

  @override
  void minimapBeginNavigation(double aspect) =>
      answer('minimapBeginNavigation($aspect)', (e) => e.minimapBeginNavigation(aspect));

  @override
  void minimapJumpNormalized(double nx, double ny) =>
      answer('minimapJumpNormalized($nx, $ny)', (e) => e.minimapJumpNormalized(nx, ny));

  @override
  void minimapEndNavigation() => answer('minimapEndNavigation()', (e) => e.minimapEndNavigation());

  @override
  void selectEmbeds(List<int> ids) => answer('selectEmbeds($ids)', (e) => e.selectEmbeds(ids));

  @override
  bool goToEmbed(int id, double width, double height, double dx, double dy) =>
      answer('goToEmbed($id, $width, $height, $dx, $dy)', (e) => e.goToEmbed(id, width, height, dx, dy));

  @override
  bool setFloatingEmbedState(int id, FloatingImageState state) =>
      answer('setFloatingEmbedState($id, ${state.name})', (e) => e.setFloatingEmbedState(id, state));

  @override
  bool floatEmbed(int id) => answer('floatEmbed($id)', (e) => e.floatEmbed(id));

  @override
  int? addMindMap(BigInt revision, String name, {(double, double)? at, NewMapLayout layout = NewMapLayout.twoSided}) =>
      answer('addMindMap($revision, $name${at == null ? '' : ', $at'}${layout == NewMapLayout.twoSided ? '' : ', ${layout.name}'})',
          (e) => e.addMindMap(revision, name, at: at, layout: layout));

  @override
  bool setAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      answer('setAssistantPin($revision, $shown, $logicalWidth)', (e) => e.setAssistantPin(revision, shown, logicalWidth));

  @override
  bool moveAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      answer('moveAssistantPin($revision, $shown, $logicalWidth)', (e) => e.moveAssistantPin(revision, shown, logicalWidth));

  @override
  bool resizeAssistantPin(BigInt revision, (double, double, double, double) shown, double logicalWidth) =>
      answer('resizeAssistantPin($revision, $shown, $logicalWidth)', (e) => e.resizeAssistantPin(revision, shown, logicalWidth));

  @override
  bool clearAssistantPin(BigInt revision) =>
      answer('clearAssistantPin($revision)', (e) => e.clearAssistantPin(revision));

  @override
  bool revealAssistantPin(BigInt revision) =>
      answer('revealAssistantPin($revision)', (e) => e.revealAssistantPin(revision));

  @override
  bool pinEmbed(int id, List<double> shown, {double? width}) =>
      answer('pinEmbed($id, $shown, $width)', (e) => e.pinEmbed(id, shown, width: width));

  @override
  bool pinWeb(int id, List<double> shown, Uint8List png, {double? width}) =>
      answer('pinWeb($id, $shown, $width)', (e) => e.pinWeb(id, shown, png, width: width));

  @override
  int? cloneEmbed(int id) => answer('cloneEmbed($id)', (e) => e.cloneEmbed(id));

  @override
  int? addPdf(String name, {required String link, required bool original, required List<PdfPages> pages,
      required List<double> rect}) =>
      answer('addPdf($name, $link, $original, $pages, $rect)',
          (e) => e.addPdf(name, link: link, original: original, pages: pages, rect: rect));

  @override
  int? addWeb(String name, String address, List<double> rect) =>
      answer('addWeb($name, $address, $rect)', (e) => e.addWeb(name, address, rect));

  @override
  bool renewWeb(int id, String address, Uint8List png) =>
      answer('renewWeb($id, $address)', (e) => e.renewWeb(id, address, png));

  @override
  bool setWebAddress(int id, String address) =>
      answer('setWebAddress($id, $address)', (e) => e.setWebAddress(id, address));

  @override
  bool setPdfView(int id, PdfPlace place) => answer('setPdfView($id, $place)', (e) => e.setPdfView(id, place));

  @override
  bool changePdfMarks(int id, {required List<int> remove, required List<AddPdfMark> add}) =>
      answer('changePdfMarks($id, $remove, ${add.length})', (e) => e.changePdfMarks(id, remove: remove, add: add));

  @override
  bool relinkPdf(int id, {required String link, required bool original}) =>
      answer('relinkPdf($id, $link, $original)', (e) => e.relinkPdf(id, link: link, original: original));

  @override
  bool keepPdfMarksInCanvas(int id, {required bool stay}) =>
      answer('keepPdfMarksInCanvas($id, $stay)', (e) => e.keepPdfMarksInCanvas(id, stay: stay));

  @override
  int recordOutsideChange() => answer('recordOutsideChange()', (e) => e.recordOutsideChange());

  @override
  List<({int step, bool redone})> takeOutsideSteps() => answer('takeOutsideSteps()', (e) => e.takeOutsideSteps());

  @override
  bool renameEmbed(int id, String name) => answer('renameEmbed($id, $name)', (e) => e.renameEmbed(id, name));

  @override
  bool startText(double x, double y) => answer('startText($x, $y)', (e) => e.startText(x, y));

  @override
  int? addText(TextContent content, {required double width, required double height}) =>
      answer('addText($content, $width, $height)', (e) => e.addText(content, width: width, height: height));

  @override
  bool setTextBackground(int id, int? background) =>
      answer('setTextBackground($id, $background)', (e) => e.setTextBackground(id, background));

  @override
  bool? changeText(int id, TextContent content, {required double width, required double height}) =>
      answer('changeText($id, $content, $width, $height)', (e) => e.changeText(id, content, width: width, height: height));

  @override
  void keepTyped(int? id, TextContent content, {required double width, required double height}) =>
      answer('keepTyped($id, $content, $width, $height)', (e) => e.keepTyped(id, content, width: width, height: height));

  @override
  int? addTypedPage(String name, String text, List<int> images, {double? paperWidthMm, double? paperHeightMm,
      required double x, required double y, required double width, required double height}) =>
      answer('addTypedPage($name, $width, $height)', (e) => e.addTypedPage(name, text, images,
          paperWidthMm: paperWidthMm, paperHeightMm: paperHeightMm, x: x, y: y, width: width, height: height));

  @override
  bool? changeTypedPage(int id, String text, List<int> images, {required double width, required double height}) =>
      answer('changeTypedPage($id, $width, $height)', (e) => e.changeTypedPage(id, text, images, width: width, height: height));

  @override
  void keepTypedPage(int id, String text, List<int> images, {required double width, required double height}) =>
      answer('keepTypedPage($id, $width, $height)', (e) => e.keepTypedPage(id, text, images, width: width, height: height));

  @override
  bool? convertTextToPage(int id, {required double width, required double height}) =>
      answer('convertTextToPage($id, $width, $height)', (e) => e.convertTextToPage(id, width: width, height: height));

  @override
  bool deleteEmbed(int id) => answer('deleteEmbed($id)', (e) => e.deleteEmbed(id));

  @override
  bool copyFloatingEmbed(int id, {required bool cut}) =>
      answer('copyFloatingEmbed($id, $cut)', (e) => e.copyFloatingEmbed(id, cut: cut));

  @override
  bool moveFloatingEmbed(int id, List<double> rect, {double? width, required bool commit}) =>
      answer('moveFloatingEmbed($id, $rect, $width, $commit)', (e) => e.moveFloatingEmbed(id, rect, width: width, commit: commit));

  @override
  bool resizePinnedEmbed(int id, List<double> rect, {required double width, required bool commit}) =>
      answer('resizePinnedEmbed($id, $rect, $width, $commit)', (e) => e.resizePinnedEmbed(id, rect, width: width, commit: commit));

  @override
  bool reorderEmbed(int id, ImageLayerStep step) => answer('reorderEmbed($id, ${step.name})', (e) => e.reorderEmbed(id, step));

  @override
  bool reorderSelection(ImageLayerStep step) => answer('reorderSelection(${step.name})', (e) => e.reorderSelection(step));

  @override
  int addPage({required bool afterActive}) => answer('addPage($afterActive)', (e) => e.addPage(afterActive: afterActive));

  @override
  bool duplicatePage(int index) => answer('duplicatePage($index)', (e) => e.duplicatePage(index));

  @override
  bool movePage(int from, int to) => answer('movePage($from, $to)', (e) => e.movePage(from, to));

  @override
  String? deletePage(int index) => answer('deletePage($index)', (e) => e.deletePage(index));

  @override
  int pageCount() => answer('pageCount()', (e) => e.pageCount(), query: true);

  @override
  String? saveBookmark(String name) => answer('saveBookmark($name)', (e) => e.saveBookmark(name));

  @override
  String? renameBookmark(int index, String name) =>
      answer('renameBookmark($index, $name)', (e) => e.renameBookmark(index, name));

  @override
  bool deleteBookmark(int index) => answer('deleteBookmark($index)', (e) => e.deleteBookmark(index));
}

String spellAnswer(String call, Object? result) => result == null ? call : '$call -> $result';
