import 'package:flutter/material.dart';

import '../canvas/adapters/helper_page.dart';
import '../canvas/adapters/web_page.dart';
import '../theme/brand.dart';
import 'pdf_search_bar.dart' show PdfHeaderButton;
import 'web_tab.dart';
import 'web_window.dart';

class SignInPage extends StatefulWidget {
  const SignInPage({super.key, required this.address, required this.start});

  final String address;
  final WebPage Function(String) start;

  @override
  State<SignInPage> createState() => _SignInPageState();
}

class _SignInPageState extends State<SignInPage> implements MicrophoneSites {
  final _allowed = <String>{};
  late final WebTab _tab;
  WebTab? _popup;

  WebTab _open(WebPage page) => WebTab(address: page.address, start: (_) => page, sites: this, onSettled: (_) {})..open();

  @override
  void initState() {
    super.initState();
    final page = widget.start(widget.address);
    _tab = _open(page);
    if (page is HelperPage) {
      page.addListener(() {
        if (page.trouble != null) _close();
      });
      page.onPopup = (child) {
        child.onClose = () {
          if (_popup?.page == child) _close();
        };
        child.addListener(() {
          if (_popup?.page == child && child.trouble == WebTrouble.crashed) page.crash();
        });
        _tab.focus.unfocus();
        setState(() => _popup = _open(child));
      };
    }
  }

  void _close() {
    final popup = _popup;
    if (popup == null) return;
    setState(() => _popup = null);
    popup.close();
    popup.dispose();
  }

  @override
  bool allows(String origin) => _allowed.contains(origin);

  @override
  void set(String origin, {required bool allowed}) {
    if (allowed) {
      _allowed.add(origin);
    } else {
      _allowed.remove(origin);
    }
  }

  @override
  void dispose() {
    _popup?.dispose();
    _tab.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final popup = _popup;
    final phone = MediaQuery.sizeOf(context).width < 600;
    final t = BrandTokens.of(context);
    return PopScope(
      canPop: popup == null,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _close();
      },
      child: Scaffold(
        backgroundColor: t.desk,
        body: SafeArea(child: Stack(fit: StackFit.expand, children: [
          ExcludeFocus(
            excluding: popup != null,
            child: Column(children: [
              WebBar.signIn(tab: _tab),
              Expanded(child: WebPageArea(tab: _tab, accepts: (_) => true, zoom: 1)),
            ]),
          ),
          if (popup != null) ...[
            const ModalBarrier(dismissible: false, color: Colors.black54),
            Padding(
              padding: EdgeInsets.all(phone ? 0 : 24),
              child: Center(child: SizedBox(
                width: phone ? double.infinity : 480,
                height: phone ? double.infinity : 600,
                child: Material(
                  clipBehavior: Clip.antiAlias,
                  borderRadius: BorderRadius.circular(phone ? 0 : 10),
                  elevation: phone ? 0 : 8,
                  color: t.surface,
                  child: Column(children: [
                    SizedBox(height: 49, child: Row(children: [
                      const SizedBox(width: 12),
                      Expanded(child: ListenableBuilder(
                        listenable: popup,
                        builder: (_, _) => Text(signInSite(popup.page!.currentAddress),
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: t.ink, fontSize: 14)),
                      )),
                      PdfHeaderButton(Icons.close, 'Close', _close),
                    ])),
                    Expanded(child: WebPageArea(tab: popup, accepts: (_) => true, zoom: 1)),
                  ]),
                ),
              )),
            ),
          ],
        ])),
      ),
    );
  }
}
