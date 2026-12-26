import 'dart:async';
import 'dart:convert';

import 'helper_page.dart';
import 'web_helper.dart';

String _document(String code) {
  const policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; "
      "font-src data:; media-src data:; base-uri 'none'; form-action 'none'; frame-src 'none'";
  final inner = '<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="$policy">$code';
  final outer = '<!doctype html><meta charset="utf-8"><style>body{margin:0}iframe{border:0;width:100vw;height:100vh;display:block}</style>'
      '<iframe sandbox="allow-scripts" allow="camera \'none\'; microphone \'none\'; clipboard-read \'none\'; clipboard-write \'none\'" '
      'srcdoc="${htmlEscape.convert(inner)}"></iframe>';
  return 'data:text/html;charset=utf-8;base64,${base64Encode(utf8.encode(outer))}';
}

class SealedPage extends HelperPage {
  SealedPage(String code, {String? program}) : super(_document(code), helper: WebHelper.visual(program: program));

  Timer? _poll;
  Timer? _deadline;
  String? error;
  void Function(double top, double end)? measured;

  void scrollTo(double top) => tell('ping', {'top': top});

  @override
  Future<bool> paste() async => true;

  @override
  void onVisualEvent(WebEvent event) {
    switch (event) {
      case {'event': 'alive'}:
        if (event case {'top': final num top, 'end': final num end} when top.isFinite && end.isFinite) {
          final limit = end.clamp(0, 33554432).toDouble();
          measured?.call(top.clamp(0, limit).toDouble(), limit);
        }
        if (loading) follow(loading: false);
        _watch();
      case {'event': 'error', 'text': final String message}:
        error = String.fromCharCodes(message.runes.take(200));
        changed();
      case {'event': 'broken' || 'crashed'}:
        _stop();
    }
  }

  void _watch() {
    _deadline?.cancel();
    _deadline = Timer(const Duration(seconds: 3), () {
      _stop();
      crash();
    });
  }

  @override
  void resize(int width, int height, double scale) {
    super.resize(width, height, scale);
    if (_poll != null || trouble != null) return;
    _watch();
    _poll = Timer.periodic(const Duration(milliseconds: 200), (_) => tell('ping'));
  }

  void _stop() {
    _poll?.cancel();
    _deadline?.cancel();
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }
}
