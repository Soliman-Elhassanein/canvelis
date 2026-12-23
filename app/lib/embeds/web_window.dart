import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_windows/webview_windows.dart';

import '../canvas/adapters/helper_page.dart';
import '../canvas/adapters/system_web_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/adapters/windows_web_page.dart';
import '../canvas/app/web_address.dart';
import '../canvas/render/website_card.dart' show websiteBarHeight;
import '../theme/brand.dart';
import 'helper_page_view.dart';
import 'pdf_search_bar.dart' show PdfHeaderButton;
import 'web_address_field.dart';
import 'web_tab.dart';

const pinnedWebsiteGroup = #pinnedWebsite;

class PinnedUse {
  const PinnedUse({required this.on, required this.start, required this.leave, this.zoom = 1, this.barShown = true});

  final bool on;
  final Future<void> Function([String? address]) start;
  final VoidCallback leave;
  final double zoom;
  final bool barShown;
}

class WebWindow extends StatelessWidget {
  const WebWindow({super.key, required this.tab, required this.accepts, this.pinned});

  final WebTab tab;
  final bool Function(PointerDownEvent event) accepts;
  final PinnedUse? pinned;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.desk,
      child: ListenableBuilder(
        listenable: tab,
        builder: (context, _) {
          final page = tab.page;
          final asking = page != null && page.asking;
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (pinned?.barShown ?? true) WebBar(tab: tab, pinned: pinned),
            if (asking && pinned == null) _question(t, page),
            Expanded(child: Stack(fit: StackFit.expand, children: [
              RepaintBoundary(key: tab.viewKey, child: Stack(fit: StackFit.expand, children: [
                if (page != null) _pageView(page),
                if (page == null)
                  _Notice(
                    text: 'This website opens when you ask for it.',
                    action: 'Open ${webSite(tab.address)}',
                    onAction: tab.open,
                  )
                else if (page.trouble case final trouble?)
                  _Notice(text: _troubleText(trouble, page.address), action: 'Try again', onAction: page.reload),
              ])),
              if (asking && pinned != null) Align(alignment: Alignment.topCenter, child: _question(t, page)),
            ])),
          ]);
        },
      ),
    );
  }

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
        zoom: pinned?.zoom, onEscape: pinned?.leave),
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

class WebBar extends StatelessWidget {
  const WebBar({super.key, required this.tab, this.pinned});

  final WebTab tab;
  final PinnedUse? pinned;

  VoidCallback _inUse(void Function(WebPage page) act) => () async {
    await pinned?.start();
    if (tab.page case final page?) act(page);
  };

  Future<void> _go(String address) async {
    if (pinned case final pinned? when tab.page == null) return pinned.start(address);
    await pinned?.start();
    tab.go(address);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return ListenableBuilder(
      listenable: tab,
      builder: (context, _) {
        final page = tab.page;
        final on = pinned?.on ?? true;
        return Container(
          height: websiteBarHeight,
          decoration: BoxDecoration(color: t.surface, border: Border(bottom: BorderSide(color: t.line))),
          child: Row(children: [
            PdfHeaderButton(Icons.arrow_back, 'Back', page != null && page.canGoBack ? _inUse((page) => page.back()) : null),
            PdfHeaderButton(Icons.arrow_forward, 'Forward', page != null && page.canGoForward ? _inUse((page) => page.forward()) : null),
            if (page != null && page.loading && on)
              PdfHeaderButton(Icons.close, 'Stop loading', page.stop)
            else
              PdfHeaderButton(Icons.refresh, 'Reload', page != null ? _inUse((page) => page.reload()) : pinned?.start),
            Expanded(child: _AddressButton(tab: tab, go: _go)),
            if (tab.microphoneAllowed && on) _MicrophoneButton(tab: tab),
            if (pinned case final pinned?) _useButton(t, pinned),
          ]),
        );
      },
    );
  }

  Widget _useButton(BrandTokens t, PinnedUse pinned) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 6),
    child: FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: pinned.on ? selectionColor : t.ink,
        foregroundColor: pinned.on ? Colors.white : t.onInk,
        minimumSize: const Size(64, 40),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
      ),
      onPressed: pinned.on ? pinned.leave : pinned.start,
      child: Text(pinned.on ? 'Done' : 'Use',
          semanticsLabel: pinned.on ? 'Done using ${webSite(tab.address)}' : 'Use ${webSite(tab.address)}'),
    ),
  );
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

class _MicrophoneButton extends StatelessWidget {
  const _MicrophoneButton({required this.tab});

  final WebTab tab;

  @override
  Widget build(BuildContext context) => MenuAnchor(
    menuChildren: [
      TapRegion(
        groupId: pinnedWebsiteGroup,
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

class _AddressButton extends StatefulWidget {
  const _AddressButton({required this.tab, required this.go});

  final WebTab tab;
  final ValueChanged<String> go;

  @override
  State<_AddressButton> createState() => _AddressButtonState();
}

class _AddressButtonState extends State<_AddressButton> {
  bool _typing = false;

  void _close() {
    if (mounted && _typing) setState(() => _typing = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final style = TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink);
    final address = widget.tab.address;
    if (_typing) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
          child: WebAddressField(
            address: address,
            style: style,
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
            onLeave: _close,
            onAddress: (address) {
              _close();
              widget.go(address);
            },
          ),
        ),
      );
    }
    return Tooltip(
      message: 'Change the address',
      excludeFromSemantics: true,
      child: TextButton(
        key: const ValueKey('web-address'),
        onPressed: () => setState(() => _typing = true),
        style: TextButton.styleFrom(
          foregroundColor: t.ink,
          textStyle: style,
          alignment: AlignmentDirectional.centerStart,
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 8),
        ),
        child: Text(webSite(address), maxLines: 1, overflow: TextOverflow.ellipsis,
            semanticsLabel: '${webSite(address)}. Change the address'),
      ),
    );
  }
}
