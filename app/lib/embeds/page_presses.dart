import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../canvas/render/frame_owner.dart';
import '../canvas/render/retained_ink.dart' show pageRect;
import '../settings.dart' show PdfTool;
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, FrameOut;
import 'pdf_pages_view.dart' show PdfPress, pdfPenButton;
import 'pdf_reading.dart';
import 'pinned_in_use.dart';

class PagePresses {
  PagePresses({required this.pageAt, required this.accepts, required this.inUse});

  final EmbedFrame? Function(Offset at) pageAt;
  final bool Function(PointerDownEvent event) accepts;
  final PinnedInUse inUse;

  static const _scrollPause = Duration(milliseconds: 500);
  static const _scrollSlop = 5.0;
  static const _pinchSlop = 0.02;

  final _held = <int, ({_PageHit hit, PointerEvent last})>{};
  ({void Function(PointerSignalEvent event)? to, bool zooms, Duration time, Offset at, int? pdf})? _scroll;
  bool _maybePinch = false;

  final _sheets = <int, Rect>{};

  void followSheets(FrameOut frame) {
    _sheets.clear();
    for (final page in frame.pages) {
      if (!page.hasOverflow) continue;
      final sheet = pageRect(page);
      for (final embed in page.pinnedEmbeds) {
        if (embed.kind == EmbedKind.pdf && !embed.fullLength) _sheets[embed.id] = sheet;
      }
    }
  }

  Rect? sheetOf(int id) => _sheets[id];

  bool onSheet(int id, Offset at) => sheetOf(id)?.contains(at) ?? true;

  bool owns(PointerEvent event) => inUse.visuals?.pad == event.pointer || _held.containsKey(event.pointer);

  EmbedFrame? _pressedAt(Offset at) => switch (pageAt(at)) {
    final page? when inUse.takesPresses(page) => page,
    _ => null,
  };

  bool covers(PointerEvent event) => owns(event) || _pressedAt(event.localPosition) != null;

  static bool _zooms(PointerSignalEvent event) =>
      event is PointerScaleEvent || HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;

  bool takesSignal(PointerSignalEvent event, void Function(PointerSignalEvent event)? under, {int? pdf}) {
    final last = _scroll;
    final previousPdf = last?.pdf;
    final zooms = _zooms(event);
    final goesOn = last != null && last.zooms == zooms && event.timeStamp - last.time < _scrollPause &&
        (event.localPosition - last.at).distance <= _scrollSlop &&
        (previousPdf == null || onSheet(previousPdf, event.localPosition));
    final to = goesOn ? last.to : under;
    _scroll = (to: to, zooms: zooms, time: event.timeStamp, at: goesOn ? last.at : event.localPosition, pdf: goesOn ? previousPdf : pdf);
    if (to == null) return false;
    to(event);
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
    return true;
  }

  bool _scrolls(EmbedFrame? page) => page != null && (inUse.id == page.id || inUse.scrolls(page));

  void _scrollPage(EmbedFrame page, _PageHit hit, PointerEvent event) {
    if (!hit.shown) return;
    if (page.kind == EmbedKind.pdf) inUse.pdfs.lastTouched = page.id;
    if (inUse.id != page.id) inUse.keepAwake(page);
    hit.send(event);
  }

  MapEntry<int, ({_PageHit hit, PointerEvent last})>? get _touch =>
      _held.entries.where((held) => held.value.last.kind == PointerDeviceKind.touch).firstOrNull;

  void _pan(double dx, double dy) {
    inUse.pdfs.controller.pan(-dx, -dy);
    inUse.pdfs.frames.changed(FrameReason.view);
  }

  void _column(PointerEvent event, _PageHit hit, int id) {
    final pdfs = inUse.pdfs;
    final reading = pdfs.readingOf(id);
    final at = event.localPosition;
    if (event is PointerSignalEvent) {
      final scroll = event is PointerScrollEvent && !_zooms(event) && !pdfs.engine.inkAboveEmbed(at.dx, at.dy);
      takesSignal(event, scroll ? (next) {
        if (next is! PointerScrollEvent) return;
        pdfs.lastTouched = id;
        _pan(next.scrollDelta.dx, next.scrollDelta.dy);
      } : null);
      return;
    }
    final end = event is PointerUpEvent || event is PointerCancelEvent;
    final captured = owns(event);
    if (end) _held.remove(event.pointer);
    if (reading == null || reading.scroll == null || reading.columnView == null) return;
    final local = at - reading.columnView!.topLeft;
    if (event is PointerDownEvent) {
      _scroll = null;
      if (event.buttons != kPrimaryButton || _held.isNotEmpty) return;
      final tool = pdfs.controller;
      final canvas = pdfs.tool(id) == PdfTool.canvas;
      final hand = canvas && tool.handSelected;
      final press = pdfs.press(id, event);
      if (press == PdfPress.ignore) return;
      if (canvas && !hand && (press != PdfPress.select || event.kind == PointerDeviceKind.touch)) return;
      if (!canvas && (press == PdfPress.scroll || reading.placeOn(local) == null)) return;
      if ((press == PdfPress.draw || press == PdfPress.erase) && reading.pdf.contents!.readOnly) return;
      if (pdfs.engine.inkAboveEmbed(at.dx, at.dy)) return;
      pdfs.lastTouched = id;
      hit.reading = reading;
      if (hand) return;
      _held[event.pointer] = (hit: hit, last: event);
      inUse.release();
      inUse.focusCanvas();
      pdfs.unpick();
      if (tool.selectionCount != 0) {
        tool.clearSelection();
        pdfs.frames.changed(FrameReason.selection);
      }
      if (reading.pressNote(local, event.pointer)) return;
      if (press == PdfPress.draw) reading.marking.startStroke(local, pdfs.pen(id));
      if (press == PdfPress.erase) reading.marking.erase(local, local);
      hit.press = press;
      return;
    }
    if (hit.reading != reading) return;
    final distance = (at - hit.localPosition).distance;
    if (!captured) {
      if (distance > 8) hit.reading = null;
      if (event is PointerUpEvent && hit.reading != null) reading.followLink(local);
      return;
    }
    if (!end) _held[event.pointer] = (hit: hit, last: event);
    final marking = reading.marking;
    if (event.pointer == marking.notePointer) {
      if (end) {
        marking.endNote(cancel: event is PointerCancelEvent);
      } else if (marking.dragging || distance > 8) {
        marking.dragNote(local);
      }
    } else if (hit.press == PdfPress.draw) {
      if (event is PointerCancelEvent) return marking.dropStroke();
      if (end) return marking.endStroke();
      marking.moveStroke(local);
    } else if (hit.press == PdfPress.erase) {
      if (end) return marking.endErasing(cancel: event is PointerCancelEvent);
      marking.erase(local - event.localDelta, local);
    } else if (event is PointerMoveEvent) {
      reading.dragPick(hit.localPosition - reading.columnView!.topLeft, local,
          viewportHeight: hit.target.size.height, pan: (dy) => _pan(0, dy));
    } else if (end) {
      if (event is PointerCancelEvent) return reading.cancelPicking();
      reading.stopPicking();
      if (reading.picker.picking) return reading.picker.finish();
      reading.click(local, event.timeStamp, twice: true, links: false);
    }
  }

  void _handle(PointerEvent event, _PageHit hit) {
    final page = hit.page;
    if (page?.kind == EmbedKind.pdf && event is PointerDownEvent && pdfPenButton(event)) return;
    if (page != null && page.kind == EmbedKind.visual) {
      if (event is PointerSignalEvent || event is PointerPanZoomStartEvent ||
          event is PointerPanZoomUpdateEvent || event is PointerPanZoomEndEvent) {
        hit.send(event);
        return;
      }
      if (event is PointerDownEvent && inUse.visuals?.id != page.id && inUse.visuals?.editing != page.id) {
        if (event.kind == PointerDeviceKind.invertedStylus) return;
        if (event.kind == PointerDeviceKind.stylus && (event.buttons != kPrimaryButton ||
            inUse.visuals?.hasEntry(page.id) != true || !hit.visualEntryControl)) {
          return;
        }
        if (event.kind == PointerDeviceKind.touch && !inUse.pdfs.controller.handSelected &&
            inUse.visuals?.prefs.settings.fingerToPan == false && inUse.visuals?.hasEntry(page.id) != true) {
          return;
        }
      }
    }
    if (page != null && page.fullLength) return _column(event, hit, page.id);
    switch (event) {
      case PointerDownEvent():
        _scroll = null;
        final middle = event.kind == PointerDeviceKind.mouse && event.buttons & kMiddleMouseButton != 0;
        if (page == null || !inUse.takesPresses(page) || middle || !accepts(event) ||
            event.kind == PointerDeviceKind.touch && _touch != null) {
          return;
        }
        if (page.kind != EmbedKind.pdf || event.kind != PointerDeviceKind.mouse || event.buttons & kPrimaryMouseButton != 0) {
          inUse.use(page);
        }
      case PointerPanZoomStartEvent():
        if (!_scrolls(page)) return;
        _maybePinch = page!.kind != EmbedKind.pdf && inUse.id != page.id;
      case PointerPanZoomUpdateEvent():
        if (!owns(event)) return;
        if (_maybePinch) {
          if ((event.scale - 1).abs() > _pinchSlop) _held.remove(event.pointer);
          if (event.localPan.distance < _scrollSlop || !owns(event)) return;
          _maybePinch = false;
        }
        _scrollPage(page!, hit, page.kind == EmbedKind.pdf || inUse.id == page.id ? event : event.copyWith(scale: 1));
        return;
      case PointerHoverEvent():
        if (page != null && inUse.takesPresses(page)) hit.send(event);
        return;
      case PointerSignalEvent():
        final scrolls = _scrolls(page) && (inUse.id == page!.id || !_zooms(event) ||
            page.kind == EmbedKind.pdf && event is PointerScrollEvent);
        takesSignal(event, scrolls ? (event) => _scrollPage(page, hit, event) : null,
            pdf: scrolls && page.kind == EmbedKind.pdf ? page.id : null);
        return;
      default:
        if (!owns(event)) return;
    }
    hit.send(event);
    if (event is PointerUpEvent || event is PointerCancelEvent || event is PointerPanZoomEndEvent) {
      _held.remove(event.pointer);
    } else {
      _held[event.pointer] = (hit: hit, last: event);
    }
  }

  PointerDownEvent? takeTouchFor(PointerDownEvent second) {
    if (second.kind != PointerDeviceKind.touch || !accepts(second)) return null;
    final touch = _touch;
    if (touch == null) return null;
    final (:hit, :last) = touch.value;
    final cancel = PointerCancelEvent(
        timeStamp: last.timeStamp, pointer: last.pointer, kind: last.kind, device: last.device, position: last.position);
    _handle(cancel.transformed(last.transform), hit);
    hit.reading = null;
    if (defaultTargetPlatform == TargetPlatform.windows) {
      hit.send(PointerUpEvent(timeStamp: last.timeStamp, pointer: last.pointer, kind: last.kind, device: last.device,
          position: const Offset(-1e5, -1e5)).transformed(last.transform));
    }
    GestureBinding.instance.pointerRouter.route(cancel);
    return PointerDownEvent(timeStamp: last.timeStamp, pointer: last.pointer, kind: last.kind, device: last.device,
        position: last.position, buttons: last.buttons, pressure: last.pressure, pressureMin: last.pressureMin,
        pressureMax: last.pressureMax).transformed(last.transform);
  }
}

class PageGate extends SingleChildRenderObjectWidget {
  const PageGate({super.key, required this.presses, required super.child});

  final PagePresses presses;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderPageGate(presses);

  @override
  void updateRenderObject(BuildContext context, RenderPageGate renderObject) => renderObject.presses = presses;
}

class RenderPageGate extends RenderProxyBox {
  RenderPageGate(this.presses);

  PagePresses presses;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final page = presses.pageAt(position);
    final inside = BoxHitTestResult();
    final path = page != null && !page.fullLength && child!.hitTest(inside, position: position) ? inside.path.toList() : const <HitTestEntry>[];
    for (final entry in page != null && presses.inUse.takesPresses(page) ? path : const <HitTestEntry>[]) {
      final HitTestEntry? seen = switch (entry.target) {
        final RenderTapRegion region => BoxHitTestEntry(region, position),
        final MouseTrackerAnnotation mouse => HitTestEntry(_PageMouse(mouse)),
        _ => null,
      };
      if (seen == null) continue;
      result.addWithRawTransform(transform: entry.transform, position: position, hitTest: (result, _) {
        result.add(seen);
        return true;
      });
    }
    result.add(_PageHit(this, position, path.isEmpty && page?.fullLength != true ? null : page, path));
    return false;
  }

  @override
  void handleEvent(PointerEvent event, HitTestEntry entry) => presses._handle(event, entry as _PageHit);
}

class _PageHit extends BoxHitTestEntry {
  _PageHit(super.target, super.localPosition, this.page, this.path);

  PdfReading? reading;
  PdfPress? press;
  final EmbedFrame? page;
  final List<HitTestEntry> path;

  bool get visualEntryControl {
    for (final entry in path) {
      if (entry.target case RenderMetaData(metaData: #visualEntryControl)) return true;
    }
    return false;
  }

  bool get shown => (path.first.target as RenderObject).attached;

  void send(PointerEvent event) {
    for (final entry in path) {
      entry.target.handleEvent(event.transformed(entry.transform!.multiplied(event.transform ?? Matrix4.identity())), entry);
    }
  }
}

class _PageMouse with Diagnosticable implements HitTestTarget, MouseTrackerAnnotation {
  const _PageMouse(this._page);

  final MouseTrackerAnnotation _page;

  @override
  MouseCursor get cursor => _page.cursor;

  @override
  PointerEnterEventListener? get onEnter => _page.onEnter;

  @override
  PointerExitEventListener? get onExit => _page.onExit;

  @override
  bool get validForMouseTracker => _page.validForMouseTracker;

  @override
  void handleEvent(PointerEvent event, HitTestEntry entry) {}

  @override
  bool operator ==(Object other) => other is _PageMouse && other._page == _page;

  @override
  int get hashCode => _page.hashCode;
}
