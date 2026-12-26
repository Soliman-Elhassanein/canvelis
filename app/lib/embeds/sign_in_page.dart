import 'package:flutter/material.dart';

import '../canvas/adapters/web_page.dart';
import '../theme/brand.dart';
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
  late final _tab = WebTab(address: widget.address, start: widget.start, sites: this, onSettled: (_) {})..open();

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
    _tab.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: BrandTokens.of(context).desk,
    body: SafeArea(child: Column(children: [
      WebBar.signIn(tab: _tab),
      Expanded(child: WebPageArea(tab: _tab, accepts: (_) => true, zoom: 1)),
    ])),
  );
}
