import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderMetaData;

import '../kit/buttons.dart';
import '../kit/controls.dart';
import '../kit/menus.dart';
import '../kit/panel.dart';
import '../src/rust/api.dart' show EmbedKind;
import '../theme/brand.dart';
import 'embed_bar.dart';
import 'embed_title.dart';

typedef PillAction = (IconData, String, VoidCallback);

class PdfMenuActions extends InheritedWidget {
  const PdfMenuActions({super.key, required this.actions, required super.child});

  final List<({String id, String label, VoidCallback run})> actions;

  @override
  bool updateShouldNotify(PdfMenuActions oldWidget) => actions != oldWidget.actions;
}

class PillTools extends InheritedWidget {
  const PillTools({required this.extra, required super.child, super.key});

  final bool extra;

  static PillTools? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<PillTools>();

  @override
  bool updateShouldNotify(PillTools old) => old.extra != extra;
}

typedef PillButton = KitButton;

class EmbedPill extends StatefulWidget {
  const EmbedPill({super.key, required this.id, required this.title, required this.rect, required this.area,
      required this.open, required this.toggle, this.dismiss, required this.drag, required this.pin, this.actions,
      this.tools, this.kind, this.fullLength = false, this.deleteLabel, this.minimize, this.focus, this.palette});

  final Object id;
  static bool fits(Rect box, {bool recorder = false}) => box.width > 40 && box.height >= (recorder ? 16 : 20);

  final EmbedTitle title;
  final Rect rect;
  final Rect area;
  final bool open;
  final VoidCallback toggle;
  final VoidCallback? dismiss;
  final Widget Function(Widget) drag;
  final ({bool pinned, VoidCallback press})? pin;
  final List<PillAction> Function(BuildContext)? actions;
  final Widget? tools;
  final String? deleteLabel;
  final EmbedKind? kind;
  final bool fullLength;
  final VoidCallback? minimize;
  bool get recorder => kind == EmbedKind.sound;
  final FocusNode? focus;
  final Rect? palette;

  @override
  State<EmbedPill> createState() => _EmbedPillState();
}

class _EmbedPillState extends State<EmbedPill> with EmbedMenu {
  bool _hover = false;
  var _shown = <String, PillAction>{};
  (int, Offset, ScrollController)? _stripDown;

  ScrollController? _toolStrip(PointerDownEvent event) {
    if (widget.kind != EmbedKind.text) return null;
    final hits = HitTestResult();
    WidgetsBinding.instance.hitTestInView(hits, event.position, event.viewId);
    for (final entry in hits.path) {
      if (entry.target case RenderMetaData(metaData: (#textSelectionStrip, ScrollController strip))) {
        return strip;
      }
    }
    return null;
  }

  void _releaseStrip() {
    final down = _stripDown;
    if (down == null) return;
    GestureBinding.instance.pointerRouter.removeRoute(down.$1, _stripEvent);
    _stripDown = null;
  }

  void _stripEvent(PointerEvent event) {
    if (event is PointerCancelEvent || event is PointerUpEvent) _releaseStrip();
  }

  @override
  void dispose() {
    _releaseStrip();
    super.dispose();
  }

  Widget _grip(Widget child) {
    final name = widget.title.name;
    return widget.drag(Semantics(
      button: true,
      expanded: widget.open,
      label: widget.open ? 'Hide actions for $name' : 'Show actions for $name',
      onTap: widget.toggle,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.grab,
        actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
          widget.toggle();
          return null;
        })},
        child: child,
      ),
    ));
  }

  static const _tools = 'tools';
  static const _minimize = 'minimize';

  static Map<String, PillAction> _identified(List<PillAction> actions) {
    final total = <int, int>{};
    for (final (icon, _, _) in actions) {
      total.update(icon.codePoint, (n) => n + 1, ifAbsent: () => 1);
    }
    final seen = <int, int>{};
    return {
      for (final action in actions)
        switch ((action.$1.codePoint, total[action.$1.codePoint]!)) {
          (final code, 1) => 'action-$code',
          (final code, final count) =>
            'action-$code-${seen.update(code, (n) => n + 1, ifAbsent: () => 1)}-of-$count',
        }: action,
    };
  }

  PanelDescription _describe(BuildContext anchor, PillAction? pin, bool overflow, bool pdfActions) {
    const general = [Icons.layers, Icons.library_add];
    const clipboard = [Icons.content_cut, Icons.content_copy];
    final actions = _identified(widget.actions!(anchor));
    _shown = {...actions, 'pin': ?pin};
    PanelButton button(MapEntry<String, PillAction> entry) {
      final (icon, label, _) = entry.value;
      return PanelButton(id: entry.key, label: label, danger: icon == Icons.delete_outline, icon: switch (icon) {
        Icons.library_add => Icons.library_add_outlined,
        Icons.layers => Icons.layers_outlined,
        _ => icon,
      });
    }
    List<PanelButton> named(bool Function(IconData) test) => [
      for (final entry in actions.entries)
        if (test(entry.value.$1)) button(entry),
    ];
    final extras = [
      if (pin != null) button(MapEntry('pin', pin)),
      ...named((icon) => !general.contains(icon) && !clipboard.contains(icon) && icon != Icons.delete_outline),
    ];
    final end = named(clipboard.contains);
    return PanelDescription(version: panelVersion, id: 'embed-pill', controls: [
      for (final icon in general) ...named((other) => other == icon),
      if (extras.isNotEmpty || widget.kind == EmbedKind.pdf && overflow) const PanelDivider(),
      ...extras,
      if (overflow && widget.tools != null) const PanelSlot(_tools),
      if (pdfActions) const PanelSlot('pdf-actions'),
      if (end.isNotEmpty) const PanelDivider(),
      ...end,
      if (named((icon) => icon == Icons.delete_outline).firstOrNull case final delete?) ...[
        const PanelDivider(),
        PanelRow(main: delete, side: widget.minimize == null ? null
            : const PanelButton(id: _minimize, label: 'Minimize to Embeds', icon: Icons.remove)),
      ],
    ]);
  }

  String? _spoken(String control) => switch (_shown[control]) {
    (Icons.library_add, final label, _) => '$label ${widget.title.name}',
    (Icons.delete_outline, _, _) => widget.deleteLabel ?? 'Delete ${widget.title.name}',
    _ => null,
  };

  void _press(PanelPress press) =>
      (press.control == _minimize ? widget.minimize : _shown[press.control]?.$3)?.call();

  Widget _bar(BrandTokens t, double width) {
    final more = widget.actions != null;
    final pdf = widget.kind == EmbedKind.pdf ? context.dependOnInheritedWidgetOfExactType<PdfMenuActions>() : null;
    final narrow = more && width < 254 && widget.tools != null;
    final overflow = !widget.fullLength && const {EmbedKind.pdf, EmbedKind.visual, EmbedKind.web}.contains(widget.kind);
    final pin = switch (widget.pin) {
      null => null,
      (pinned: true, :final press) => (Icons.push_pin, 'Float on screen', press),
      (pinned: false, :final press) => (Icons.push_pin_outlined, 'Pin to canvas', press),
    };
    final title = widget.title;
    return Material(
      type: MaterialType.transparency,
      child: Row(children: [
        SizedBox(
          key: ValueKey('embed-grip-${widget.id}'),
          width: 36,
          height: 38,
          child: _grip(Icon(Icons.drag_indicator, color: t.grip, size: 19)),
        ),
        Expanded(child: title.onRename == null ? widget.drag(title) : title),
        if (widget.tools case final tools?) ConstrainedBox(
          constraints: BoxConstraints(maxWidth: math.max(0, width - (!more ? 71 : narrow ? 134 : 198))),
          child: FilledButtonTheme(
            data: FilledButtonThemeData(style: FilledButton.styleFrom(
              backgroundColor: t.selected, foregroundColor: t.actionFill,
              minimumSize: const Size(52, 34), padding: const EdgeInsets.symmetric(horizontal: 10),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            )),
            child: FittedBox(fit: BoxFit.scaleDown, child: overflow ? PillTools(extra: false, child: tools) : tools),
          ),
        ),
        Container(width: 1, height: 18, color: t.line),
        if (pin case (final icon, final label, final press) when !narrow)
          KitButton(icon, label, press, selected: widget.pin!.pinned, focus: widget.focus),
        if (more) SizedBox(width: 36, child: KitMenu(
          controller: menu,
          focus: narrow || pin == null ? widget.focus : null,
          tapGroup: pinnedEmbedGroup,
          describe: (anchor) => _describe(anchor, narrow ? pin : null, overflow, pdf?.actions.isNotEmpty == true),
          spoken: _spoken,
          slot: (slot) => slot == 'pdf-actions' ? Column(mainAxisSize: MainAxisSize.min, children: [
            for (final action in pdf!.actions)
              KitMenuAction(action.label, action.run, key: ValueKey(action.id), icon: Icons.extension_outlined, wraps: true),
          ]) : MetaData(
            metaData: (#embedPill, widget.id),
            child: PillTools(extra: true, child: widget.tools!),
          ),
          onPress: _press,
        )),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final open = widget.open;
    final area = widget.area;
    final box = widget.rect;
    if (!EmbedPill.fits(box, recorder: widget.recorder) || area.width < 116 || area.height < 48 || !box.overlaps(area)) {
      return const SizedBox.shrink();
    }
    final width = math.min(switch (widget.kind) {
      EmbedKind.image || EmbedKind.mindMap => 234.0,
      EmbedKind.sound => 202.0,
      EmbedKind.text => 268.0,
      EmbedKind.page || null => 304.0,
      EmbedKind.web => 370.0,
      EmbedKind.visual => 360.0,
      EmbedKind.pdf => !widget.fullLength && widget.pin?.pinned == true ? 378.0 : 430.0,
    }, area.width - 8);
    final hit = open ? width : 64.0;
    var left = (box.center.dx - hit / 2).clamp(area.left, math.max(area.left, area.right - hit)).toDouble();
    var top = (box.top - 48).clamp(area.top, math.max(area.top, area.bottom - 48));
    if (open && box.height < 72 && top + 48 > box.bottom - 24 && box.bottom + 72 < area.bottom) {
      top = box.bottom + 24;
    }
    const hoverSize = Size(49, 6);
    final offset = Offset(0, open ? 0 : 6);
    final target = Rect.fromLTWH(left, top.toDouble(), hit, 48);
    if (widget.palette case final palette? when palette.overlaps(target)) {
      if (palette.right + hit + 4 <= area.right) {
        left = palette.right + 4;
      } else if (palette.left - hit - 4 >= area.left) {
        left = palette.left - hit - 4;
      } else if (palette.top - 52 >= area.top) {
        top = palette.top - 52;
      } else if (palette.bottom + 52 <= area.bottom) {
        top = palette.bottom + 4;
      }
    }
    final reduced = MediaQuery.disableAnimationsOf(context);
    return Stack(children: [
      Positioned(
        key: ValueKey('embed-pill-${widget.id}'),
        left: left, top: top.toDouble(), width: hit, height: 48,
        child: MetaData(metaData: (#embedPill, widget.id), child: TapRegion(
          groupId: pinnedEmbedGroup,
          onTapOutside: open ? (event) {
            if (event.buttons != kPrimaryButton) return;
            final stack = context.findRenderObject() as RenderBox;
            if (box.contains(stack.globalToLocal(event.position))) return;
            if (_toolStrip(event) case final strip?) {
              _releaseStrip();
              _stripDown = (event.pointer, event.position, strip);
              GestureBinding.instance.pointerRouter.addRoute(event.pointer, _stripEvent);
              return;
            }
            (widget.dismiss ?? widget.toggle)();
          } : null,
          onTapUpOutside: open ? (event) {
            if (_stripDown case (final pointer, final start, final strip) when pointer == event.pointer) {
              _releaseStrip();
              if (!strip.hasClients || strip.position.isScrollingNotifier.value) return;
              if ((event.position - start).distance <= kTouchSlop) widget.toggle();
            }
          } : null,
          child: MouseRegion(
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: Stack(clipBehavior: Clip.none, alignment: Alignment.center, children: [
              Transform.translate(offset: offset, child: OverflowBox(
                minWidth: 0, maxWidth: math.max(hit, width),
                minHeight: 0, maxHeight: 48,
                child: AnimatedContainer(
                  key: ValueKey('embed-pill-face-${widget.id}'),
                  duration: reduced ? Duration.zero : const Duration(milliseconds: 240),
                  curve: const Cubic(.2, .8, .2, 1),
                  width: open ? width : (_hover ? hoverSize.width : widget.recorder ? 23 : 40),
                  height: open ? 38 : (_hover ? hoverSize.height : widget.recorder ? 3 : 5),
                  decoration: BoxDecoration(
                    color: open ? t.surface : _hover ? t.graphite : t.grip,
                    borderRadius: BorderRadius.circular(open ? 14 : 40),
                    boxShadow: open ? [BoxShadow(color: t.line, spreadRadius: 1),
                      BoxShadow(color: t.shadow.withValues(alpha: .08), blurRadius: 12, offset: const Offset(0, 4))] : [],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: !open ? null : OverflowBox(
                    minWidth: width, maxWidth: width, minHeight: 38, maxHeight: 38,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0, end: 1),
                      duration: reduced ? Duration.zero : const Duration(milliseconds: 210),
                      curve: const Interval(90 / 210, 1),
                      builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
                      child: EmbedControl(child: _bar(t, width)),
                    ),
                  ),
                ),
              )),
              if (!open) Positioned.fill(child: _grip(const SizedBox.expand())),
            ]),
          ),
        )),
      ),
    ]);
  }
}
