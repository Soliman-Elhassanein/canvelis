import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_windows/webview_windows.dart';

import '../canvas/adapters/helper_page.dart';
import '../canvas/adapters/system_web_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/adapters/web_blocking.dart';
import '../canvas/adapters/windows_web_page.dart';
import '../canvas/app/web_address.dart';
import '../theme/brand.dart';
import 'embed_bar.dart';
import 'embed_title.dart';
import 'helper_page_view.dart';
import 'pdf_search_bar.dart' show PdfHeaderButton;
import 'web_address_field.dart';
import 'web_tab.dart';

class WebWindow extends StatelessWidget {
  const WebWindow({super.key, required this.tab, required this.accepts, required this.title, this.zoom = 1});

  final WebTab tab;
  final bool Function(PointerDownEvent event) accepts;
  final EmbedTitle title;
  final double zoom;

  @override
  Widget build(BuildContext context) => Material(
    color: BrandTokens.of(context).desk,
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      WebBar(tab: tab, title: title),
      Expanded(child: WebPageArea(tab: tab, accepts: accepts, zoom: zoom)),
    ]),
  );
}

class PageSnapshots extends InheritedWidget {
  const PageSnapshots({super.key, required this.images, required super.child});

  final Map<WebPage, ui.Image?> images;

  @override
  bool updateShouldNotify(PageSnapshots oldWidget) => images != oldWidget.images;
}

class WebPageArea extends StatelessWidget {
  const WebPageArea({super.key, required this.tab, required this.accepts, required this.zoom, this.onEscape});

  final WebTab tab;
  final bool Function(PointerDownEvent event) accepts;
  final double zoom;
  final VoidCallback? onEscape;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: tab,
    builder: (context, _) {
      final t = BrandTokens.of(context);
      final page = tab.page;
      final snapshots = context.dependOnInheritedWidgetOfExactType<PageSnapshots>()?.images;
      final frozen = snapshots?.containsKey(page) ?? false;
      final question = page != null && page.asking ? _question(t, page) : null;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (onEscape == null) ?question,
        Expanded(child: Stack(fit: StackFit.expand, children: [
          RepaintBoundary(key: tab.viewKey, child: Stack(fit: StackFit.expand, children: [
            if (page != null) Offstage(offstage: frozen, child: _pageView(page)),
            if (frozen) ColoredBox(color: t.desk, child: RawImage(image: snapshots![page], fit: BoxFit.fill)),
            if (page == null)
              _Notice(
                text: 'This website opens when you ask for it.',
                action: 'Open ${webSite(tab.address)}',
                onAction: tab.open,
              )
            else if (page.trouble case final trouble?)
              _Notice(text: _troubleText(trouble, page.address), action: 'Try again', onAction: page.reload),
          ])),
          if (onEscape != null && question != null) Align(alignment: Alignment.topCenter, child: question),
        ])),
      ]);
    },
  );

  Widget _question(BrandTokens t, WebPage page) => Semantics(
    liveRegion: true,
    child: Container(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(color: t.surface, border: Border(bottom: BorderSide(color: t.line))),
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          Text('${webSite(page.address)} wants to use your microphone.', style: TextStyle(fontSize: 14, color: t.ink)),
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(72, 48)),
            onPressed: () => tab.answerMicrophone(allow: false),
            child: const Text('Block'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(72, 48)),
            onPressed: () => tab.answerMicrophone(allow: true),
            child: const Text('Allow'),
          ),
        ],
      ),
    ),
  );

  Widget _pageView(WebPage page) => switch (page) {
    HelperPage() => HelperPageView(key: ObjectKey(page), page: page, focus: tab.focus, accepts: accepts,
        zoom: zoom, onEscape: onEscape),
    SystemWebPage(:final controller) => WebViewWidget(
      key: ObjectKey(page),
      controller: controller,
      gestureRecognizers: {Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new)},
    ),
    WindowsWebPage(ready: true, :final controller, :final permission) =>
      KeyedSubtree(key: ObjectKey(page), child: Webview(controller, permissionRequested: permission)),
    _ => const SizedBox.shrink(),
  };

  static String _troubleText(WebTrouble trouble, String address) => switch (trouble) {
    WebTrouble.unreachable => "Canvelis can't reach ${webSite(address)}. Check the address and your internet connection.",
    WebTrouble.crashed => 'This website stopped working.',
    WebTrouble.cannotStart when defaultTargetPlatform == TargetPlatform.windows =>
      "Canvelis can't open websites here. Microsoft Edge WebView2 may be missing.",
    WebTrouble.cannotStart => "Canvelis can't open websites right now. If another Canvelis has one open, close it there first.",
    WebTrouble.unsafe =>
      "Your system doesn't let Canvelis run websites safely apart from your files, so they stay closed.",
  };
}

class WebBar extends StatefulWidget {
  const WebBar({super.key, required this.tab, required EmbedTitle this.title, this.start});

  const WebBar.signIn({super.key, required this.tab}) : title = null, start = null;

  final WebTab tab;
  final EmbedTitle? title;
  final void Function([String? address])? start;

  @override
  State<WebBar> createState() => _WebBarState();
}

class _WebBarState extends State<WebBar> {
  static const _button = 48.0;
  static const _roomForBoth = 240.0;
  static const _roomForName = 120.0;

  bool _typing = false;

  WebTab get _tab => widget.tab;

  VoidCallback _inUse(void Function(WebPage page) act) => () {
    widget.start?.call();
    if (_tab.page case final page?) act(page);
  };

  void _go(String address) {
    _close();
    if (widget.start case final start? when _tab.page == null) return start(address);
    widget.start?.call();
    _tab.go(address);
  }

  void _type() => setState(() => _typing = true);

  void _close() {
    if (mounted && _typing) setState(() => _typing = false);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, constraints) => ListenableBuilder(
    listenable: includesBlocking && supportsBlocking ? Listenable.merge([_tab, webBlocking]) : _tab,
    builder: (context, _) {
      final page = _tab.page;
      final microphone = _tab.microphoneAllowed && _tab.attended;
      final shield = includesBlocking && supportsBlocking && webBlocking.enabled;
      final room = constraints.maxWidth - (shield ? 4 : 3) * _button - (microphone ? _button : 0);
      final wide = room >= _roomForBoth;
      final tight = room < _roomForName + _button;
      final back = page != null && page.canGoBack;
      final forward = page != null && page.canGoForward;
      final signIn = widget.title == null;
      final address = signIn ? page!.currentAddress : _tab.address;
      final compact = widget.start != null && constraints.maxWidth < 304 + (microphone ? _button : 0) + (shield ? _button : 0);
      final controls = [
        if (!compact && (back || !tight || signIn)) PdfHeaderButton(Icons.arrow_back, 'Back', back ? _inUse((page) => page.back()) : null),
        if (!compact && (forward || !tight || signIn)) PdfHeaderButton(Icons.arrow_forward, 'Forward', forward ? _inUse((page) => page.forward()) : null),
        if (!compact || !_typing && constraints.maxWidth >= 160)
          if (!signIn && page != null && page.loading && _tab.live)
            PdfHeaderButton(Icons.close, 'Stop loading', page.stop)
          else
            PdfHeaderButton(Icons.refresh, 'Reload', page != null ? _inUse((page) => page.reload()) : widget.start),
        if (_typing)
          Expanded(child: _AddressField(key: signIn ? ValueKey(address) : null, address: address, go: _go, onLeave: _close))
        else if (wide || signIn)
          Expanded(child: _AddressButton(address: address, onPressed: _type, signIn: signIn))
        else
          PdfHeaderButton(Icons.language, 'Change the address', _type, key: const ValueKey('web-address')),
        if (microphone && (!compact || constraints.maxWidth >= 208)) _MicrophoneButton(tab: _tab),
        if (includesBlocking && shield && (!compact || constraints.maxWidth >= (microphone ? 256 : 208)))
          _Shield(Uri.tryParse(page?.currentAddress ?? address)?.host ?? ''),
      ];
      if (widget.title case final title?) {
        return EmbedBar(title: title, named: wide || !_typing && (!compact || constraints.maxWidth >= 112), children: controls);
      }
      final t = BrandTokens.of(context);
      return Container(
        height: 49,
        color: t.surface,
        child: Row(children: [
          if (constraints.maxWidth >= 600)
            Expanded(child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text('Sign in to websites', maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: t.ink)),
            )),
          ...controls,
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: selectionColor,
                foregroundColor: Colors.white,
                minimumSize: const Size(64, 40),
                padding: const EdgeInsets.symmetric(horizontal: 16),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
              ),
              onPressed: () => Navigator.pop(context),
              child: const Text('Done'),
            ),
          ),
        ]),
      );
    },
  ));
}

class _Notice extends StatelessWidget {
  const _Notice({required this.text, required this.action, required this.onAction});

  final String text;
  final String action;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return ColoredBox(
      color: t.desk,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 300),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(text, textAlign: TextAlign.center, style: TextStyle(fontSize: 14, height: 1.4, color: t.ink)),
              const SizedBox(height: 16),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(120, 48)),
                onPressed: onAction,
                child: Text(action, maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

class _Shield extends StatelessWidget {
  const _Shield(this.host);

  final String host;

  @override
  Widget build(BuildContext context) {
    final paused = webBlocking.allows(host);
    final available = host.isNotEmpty;
    return MenuAnchor(
      menuChildren: [
        TapRegion(
          groupId: pinnedEmbedGroup,
          child: MenuItemButton(
            onPressed: () => webBlocking.toggleHost(host),
            child: Text(paused ? 'Restore blocking for $host' : 'Turn off blocking for $host'),
          ),
        ),
      ],
      builder: (context, menu, _) => PdfHeaderButton(
        available && !paused ? Icons.shield : Icons.shield_outlined,
        'Website blocking',
        available ? () => menu.isOpen ? menu.close() : menu.open() : null,
        selected: menu.isOpen,
      ),
    );
  }
}

class _MicrophoneButton extends StatelessWidget {
  const _MicrophoneButton({required this.tab});

  final WebTab tab;

  @override
  Widget build(BuildContext context) => MenuAnchor(
    menuChildren: [
      TapRegion(
        groupId: pinnedEmbedGroup,
        child: MenuItemButton(
          style: MenuItemButton.styleFrom(minimumSize: const Size(200, 48)),
          onPressed: tab.takeBackMicrophone,
          child: const Text('Stop allowing the microphone'),
        ),
      ),
    ],
    builder: (context, menu, _) => PdfHeaderButton(
      tab.page!.microphoneOn ? Icons.mic : Icons.mic_none,
      '${webSite(tab.page!.address)} may use the microphone',
      () => menu.isOpen ? menu.close() : menu.open(),
      selected: menu.isOpen,
    ),
  );
}

TextStyle _addressStyle(BrandTokens t) => TextStyle(fontSize: 14, color: t.ink);

class _AddressField extends StatelessWidget {
  const _AddressField({super.key, required this.address, required this.go, required this.onLeave});

  final String address;
  final ValueChanged<String> go;
  final VoidCallback onLeave;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8),
    child: CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): onLeave},
      child: WebAddressField(
        address: address,
        style: _addressStyle(BrandTokens.of(context)),
        decoration: const InputDecoration(
          isDense: true,
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          errorBorder: InputBorder.none,
          focusedErrorBorder: InputBorder.none,
          errorStyle: TextStyle(fontSize: 11, height: 1),
          contentPadding: EdgeInsets.zero,
        ),
        onLeave: onLeave,
        onAddress: go,
      ),
    ),
  );
}

class _AddressButton extends StatelessWidget {
  const _AddressButton({required this.signIn, required this.address, required this.onPressed});

  final String address;
  final bool signIn;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final site = signIn ? '' : webSite(address);
    return Tooltip(
      message: 'Change the address',
      excludeFromSemantics: true,
      child: TextButton(
        key: const ValueKey('web-address'),
        onPressed: onPressed,
        style: TextButton.styleFrom(
          foregroundColor: t.ink,
          alignment: AlignmentDirectional.centerStart,
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 8),
        ),
        child: signIn ? SignInAddress(address, editable: true) : Text(site, style: _addressStyle(t), maxLines: 1, overflow: TextOverflow.ellipsis,
            semanticsLabel: '$site. Change the address'),
      ),
    );
  }
}

class SignInAddress extends StatelessWidget {
  const SignInAddress(this.address, {super.key, this.editable = false});

  final String address;
  final bool editable;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, constraints) {
    final site = _signInSite(address);
    final style = DefaultTextStyle.of(context).style.merge(_addressStyle(BrandTokens.of(context)));
    final painter = TextPainter(textDirection: TextDirection.ltr, textScaler: MediaQuery.textScalerOf(context));
    String suffix(int start) => start == 0 ? site : '…${site.substring(start)}';
    var start = 0;
    var end = site.length;
    while (start < end) {
      final middle = (start + end) ~/ 2;
      painter.text = TextSpan(text: suffix(middle), style: style);
      painter.layout();
      if (painter.width > constraints.maxWidth) {
        start = middle + 1;
      } else {
        end = middle;
      }
    }
    painter.dispose();
    return Text(suffix(start), style: style, maxLines: 1, textDirection: TextDirection.ltr,
        semanticsLabel: editable ? '$site. Change the address' : site);
  });
}

String _signInSite(String address) {
  if (address.isEmpty || address == 'about:blank') return '';
  final uri = Uri.tryParse(address);
  if (uri == null || uri.host.isEmpty || !(uri.isScheme('https') || uri.isScheme('http'))) {
    return '${address.split(':').first}:';
  }
  return uri.isScheme('https') ? uri.origin.replaceFirst('https://', '') : uri.origin;
}
