import 'package:flutter/material.dart';

import '../canvas/app/web_address.dart';

class WebAddressField extends StatefulWidget {
  const WebAddressField({super.key, this.address = '', required this.onAddress, this.onLeave, this.decoration = const InputDecoration(),
      this.style, this.autofocus = true});

  final bool autofocus;
  final String address;
  final ValueChanged<String> onAddress;
  final VoidCallback? onLeave;
  final InputDecoration decoration;
  final TextStyle? style;

  @override
  State<WebAddressField> createState() => WebAddressFieldState();
}

class WebAddressFieldState extends State<WebAddressField> {
  late final _text = TextEditingController(text: widget.address)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.address.length);
  final _focus = FocusNode();
  bool _wrong = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) widget.onLeave?.call();
    });
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void submit() {
    if (webAddress(_text.text) case final address?) {
      widget.onAddress(address);
      return;
    }
    setState(() => _wrong = true);
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) => DefaultTextEditingShortcuts(
    child: TextField(
      key: const ValueKey('web-address-field'),
      controller: _text,
      focusNode: _focus,
      autofocus: widget.autofocus,
      autocorrect: false,
      enableSuggestions: false,
      keyboardType: TextInputType.url,
      textInputAction: TextInputAction.go,
      textDirection: TextDirection.ltr,
      style: widget.style,
      decoration: widget.decoration.copyWith(errorText: _wrong ? 'Type words to search for, or an address such as example.com' : null, errorMaxLines: 2),
      onChanged: (_) {
        if (_wrong) setState(() => _wrong = false);
      },
      onSubmitted: (_) => submit(),
    ),
  );
}
