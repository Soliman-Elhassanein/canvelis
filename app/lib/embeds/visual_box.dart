import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'embed_bar.dart';
import 'embed_corner.dart';
import 'embed_title.dart';
import 'helper_page_view.dart';
import 'pdf_search_bar.dart' show PdfHeaderButton;
import 'visual_windows.dart';

class VisualBar extends StatelessWidget {
  const VisualBar({super.key, required this.windows, required this.id, required this.title});

  final VisualWindows windows;
  final int id;
  final EmbedTitle title;

  @override
  Widget build(BuildContext context) {
    final visual = windows.engine.visual(id);
    final editing = windows.editing == id;
    final bar = EmbedBar(
      title: title,
      leading: Padding(padding: const EdgeInsets.only(left: 14),
          child: Icon(Icons.auto_awesome, size: 20, color: BrandTokens.of(context).graphite)),
      pinned: editing || visual?.$1 == '' ? null : PinnedUse(
        on: windows.id == id && windows.page != null,
        start: () => windows.use(id),
        leave: windows.rest,
      ),
      children: [
        if (Platform.isLinux && !editing && visual != null) ...[
          if (visual.$3 > 1) ...[
            PdfHeaderButton(Icons.chevron_left, 'Previous version', visual.$2 == 0 ? null : () => windows.choose(id, visual.$2 - 1), width: 36),
            Text('${visual.$2 + 1}/${visual.$3}'),
            PdfHeaderButton(Icons.chevron_right, 'Next version',
                visual.$2 + 1 == visual.$3 ? null : () => windows.choose(id, visual.$2 + 1), width: 36),
          ],
          PdfHeaderButton(Icons.edit_outlined, 'Change it', () => windows.ask(id), width: 40, selected: windows.prompt?.target == id),
          if (visual.$1.isNotEmpty) PdfHeaderButton(Icons.code, 'See the code', () => windows.edit(id), width: 40),
        ],
      ],
    );
    return LayoutBuilder(builder: (_, size) => size.maxWidth >= 320 ? bar :
      SingleChildScrollView(scrollDirection: Axis.horizontal, reverse: true, child: SizedBox(width: 320, child: bar)));
  }
}

class VisualBox extends StatelessWidget {
  const VisualBox({super.key, required this.windows, required this.id, required this.zoom, this.still});

  final VisualWindows windows;
  final int id;
  final double zoom;
  final Widget? still;

  @override
  Widget build(BuildContext context) {
    final active = windows.id == id;
    final corner = EmbedCornerMark.side / zoom;
    if (windows.editing == id) {
      return _Code(windows: windows, corner: corner, save: (code) => windows.save(id, code));
    }
    if (Platform.isLinux && windows.engine.visual(id)?.$1 == '') {
      return LayoutBuilder(builder: (_, room) {
        windows.layout(id, room.biggest);
        final draft = windows.prompt;
        if (draft != null && draft.target == id && draft.waiting) {
          return Center(child: Text(draft.fixing ? 'Fixing the answer…' : 'Working on your visual…'));
        }
        return Center(child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.auto_awesome, size: 30),
          const SizedBox(height: 10),
          const Text('Say what you want below,\nor bring your own code.', textAlign: TextAlign.center),
          const SizedBox(height: 10),
          OutlinedButton.icon(onPressed: () => windows.edit(id), icon: const Icon(Icons.content_paste), label: const Text('Paste code')),
        ])));
      });
    }
    final page = active ? windows.page : null;
    final ask = active && windows.asking;
    final error = active ? windows.failure : null;
    return _VisualInput(box: this, child: Stack(fit: StackFit.expand, children: [
      if (active && windows.previous != null)
        RawImage(image: windows.previous, fit: BoxFit.fill)
      else if (page != null && still != null)
        still!,
      if (page != null)
        HelperPageView(key: ObjectKey(page), page: page, focus: windows.focus, accepts: windows.accepts,
            zoom: zoom, onEscape: windows.rest, scrollable: windows.inUse(id))
      else
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () { if (windows.id != id) windows.use(id); },
          child: active && windows.previous != null ? null : still,
        ),
      if (ask || error != null)
        Align(alignment: Alignment.bottomCenter, child: Material(
          color: BrandTokens.of(context).surface,
          child: SingleChildScrollView(padding: const EdgeInsets.all(12), child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(ask ? Icons.shield_outlined : Icons.error_outline, size: 20),
                const SizedBox(width: 8),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (ask) const Text('Someone else wrote this visual.', style: TextStyle(fontWeight: FontWeight.bold)),
                  Text(error ?? 'It came with the canvas. Run it only if you trust the code.', maxLines: 5, overflow: TextOverflow.ellipsis),
                ])),
              ]),
              const SizedBox(height: 8),
              _Actions(corner: corner, child: Wrap(alignment: WrapAlignment.end, crossAxisAlignment: WrapCrossAlignment.center, spacing: 6, children: [
                if (!Platform.isLinux)
                  FilledButton(onPressed: windows.rest, child: const Text('Done'))
                else ...[
                  TextButton(onPressed: () => windows.edit(id), child: const Text('See the code')),
                  if (ask) OutlinedButton(onPressed: windows.rest, child: const Text('Not now')),
                  if (page != null)
                    FilledButton(onPressed: windows.dismiss, child: const Text('Dismiss'))
                  else
                    FilledButton(onPressed: () => ask ? windows.confirm(id) : windows.use(id), child: Text(ask ? 'Run it' : 'Start over')),
                ],
              ])),
            ],
          )),
        )),
    ]));
  }
}

class _VisualInput extends StatefulWidget {
  const _VisualInput({required this.box, required this.child});
  final VisualBox box;
  final Widget child;

  @override
  State<_VisualInput> createState() => _VisualInputState();
}

class _VisualInputState extends State<_VisualInput> {
  VisualWindows get windows => widget.box.windows;
  int get id => widget.box.id;
  bool get floating => widget.box.still != null;
  int? _finger;
  final _drawing = <int, PointerDownEvent?>{};
  bool _onCanvas = false;
  Offset? _last;

  bool _scroll(double dy) {
    final size = context.size!;
    final taken = windows.scroll(id, size, dy);
    if (!taken && floating && dy != 0) {
      windows.measure(id, size, () => mounted && context.size == size, by: dy);
    }
    return taken || floating;
  }

  void _measure(Offset position) {
    _last = position;
    final box = context.findRenderObject()! as RenderBox;
    final size = box.size;
    windows.measure(id, size, () => mounted && box.attached && box.size == size && _last == position &&
        (Offset.zero & size).contains(box.globalToLocal(position)));
  }

  void _wheel(PointerSignalEvent event) {
    if (windows.inUse(id)) return;
    final keys = HardwareKeyboard.instance;
    if (event is PointerScrollEvent && !keys.isControlPressed && !keys.isMetaPressed) {
      final last = windows.canvasWheel;
      final passing = last != null && event.timeStamp - last.timeStamp < const Duration(milliseconds: 500) &&
          (event.position - last.position).distance <= 5;
      if (!passing && _scroll(event.scrollDelta.dy)) {
        GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
        return;
      }
      if (!floating && event.scrollDelta.dy != 0) _measure(event.position);
    }
    if (floating) windows.canvasInput(event);
  }

  void _pad(PointerEvent event) {
    if (windows.inUse(id)) {
      windows.pad = event is PointerPanZoomEndEvent ? null : event.pointer;
      return;
    }
    if (event is PointerPanZoomStartEvent) {
      _onCanvas = false;
      _last = null;
    } else if (event is PointerPanZoomUpdateEvent) {
      if (event.scale != 1) {
        _last = null;
        _onCanvas = true;
      } else if (!_onCanvas && (floating || event.localPanDelta.dy != 0)) {
        if (_scroll(-event.localPanDelta.dy)) {
          windows.pad = event.pointer;
          return;
        }
        _last = event.position;
        _onCanvas = true;
      }
    } else if (_last case final position?) {
      _measure(position);
    }
    windows.pad = null;
    if (floating) windows.canvasInput(event);
  }

  void _down(PointerDownEvent event) {
    if (!windows.accepts(event)) return;
    if (windows.id == id) {
      windows.pressed(id);
    } else if (event.kind == PointerDeviceKind.touch && (windows.hand() || windows.prefs.settings.fingerToPan)) {
      windows.touching = id;
      _finger = event.pointer;
      _onCanvas = false;
    } else if (floating && event.kind == PointerDeviceKind.touch) {
      _drawing[event.pointer] = event;
    }
  }

  void _lift(PointerEvent event) {
    if (_drawing.containsKey(event.pointer)) {
      if (_drawing.remove(event.pointer) == null) windows.canvasInput(event, draw: true);
      return;
    }
    if (_finger != event.pointer) return;
    _finger = null;
    if (_onCanvas && event is PointerUpEvent) _measure(event.position);
    windows.lift(id);
  }

  void _move(PointerMoveEvent event) {
    if (_drawing.containsKey(event.pointer)) {
      final down = _drawing[event.pointer];
      if (down != null) {
        if ((event.position - down.position).distance <= kTouchSlop) return;
        _drawing[event.pointer] = null;
        windows.canvasInput(down, draw: true);
      }
      windows.canvasInput(event, draw: true);
      return;
    }
    if (_finger != event.pointer) return;
    if (!_onCanvas && _scroll(-event.localDelta.dy)) return;
    _onCanvas = true;
    windows.canvasInput(event);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (_, constraints) {
    windows.layout(id, constraints.biggest);
    return MouseRegion(
      onExit: (_) => _last = null,
      child: Listener(
        onPointerDown: _down,
        onPointerMove: _move,
        onPointerUp: _lift,
        onPointerCancel: _lift,
        onPointerSignal: _wheel,
        onPointerPanZoomStart: _pad,
        onPointerPanZoomUpdate: _pad,
        onPointerPanZoomEnd: _pad,
        child: widget.child,
      ),
    );
  });
}

class _Actions extends StatelessWidget {
  const _Actions({required this.corner, required this.child});

  final double corner;
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, room) {
    final padding = room.maxWidth - 2 * corner >= 300
        ? EdgeInsets.symmetric(horizontal: corner)
        : EdgeInsets.only(bottom: corner);
    return Padding(padding: padding, child: child);
  });
}

class _Code extends StatelessWidget {
  const _Code({required this.windows, required this.corner, required this.save});

  final VisualWindows windows;
  final double corner;
  final ValueChanged<String> save;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final text = windows.draft;
    return Material(color: t.surface, child: LayoutBuilder(builder: (context, room) => Column(children: [
      Expanded(child: DefaultTextEditingShortcuts(child: TextField(
        controller: text,
        focusNode: windows.codeFocus,
        onTapOutside: (_) => windows.focusCanvas(),
        expands: true,
        maxLines: null,
        autocorrect: false,
        enableSuggestions: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        textAlignVertical: TextAlignVertical.top,
        style: const TextStyle(fontFamily: 'IBMPlexMono', fontSize: 12, height: 1.55),
        decoration: const InputDecoration(hintText: 'Paste code', contentPadding: EdgeInsets.all(12),
            enabledBorder: InputBorder.none, focusedBorder: InputBorder.none),
      ))),
      ValueListenableBuilder(valueListenable: text, builder: (context, value, _) {
        final bytes = utf8.encode(value.text).length;
        final tooLong = bytes > visualCodeBytes;
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: room.maxHeight),
          child: SingleChildScrollView(padding: const EdgeInsets.all(6), child: _Actions(corner: corner, child: Row(children: [
            Expanded(child: FittedBox(fit: BoxFit.scaleDown, child: Text(
              tooLong ? 'Over 200 KB' : '${(bytes / 1000).toStringAsFixed(1)} KB of 200 KB',
              style: TextStyle(fontSize: 12, color: tooLong ? Theme.of(context).colorScheme.error : t.graphite),
            ))),
            const SizedBox(width: 6),
            OutlinedButton(onPressed: windows.cancel, child: const Text('Cancel')),
            const SizedBox(width: 6),
            FilledButton(onPressed: tooLong || value.text.trim().isEmpty ? null : () => save(value.text),
                child: const Text('Save and run')),
          ]))),
        );
      }),
    ])));
  }
}
