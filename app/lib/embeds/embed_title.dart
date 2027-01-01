import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';

class EmbedTitle extends StatefulWidget {
  const EmbedTitle({super.key, required this.name, required this.onRename, this.onStart, this.hint});

  final String name;
  final ValueChanged<String>? onRename;
  final VoidCallback? onStart;
  final String? hint;

  @override
  State<EmbedTitle> createState() => _EmbedTitleState();
}

class _EmbedTitleState extends State<EmbedTitle> {
  bool _typing = false;
  FocusNode? _focusBefore;

  void _type() {
    widget.onStart?.call();
    _focusBefore = FocusManager.instance.primaryFocus;
    setState(() => _typing = true);
  }

  void _close({bool refocus = false}) {
    if (!mounted || !_typing) return;
    setState(() => _typing = false);
    if (refocus && _focusBefore?.context != null) _focusBefore!.requestFocus();
    _focusBefore = null;
  }

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink);
    if (_typing) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => _close(refocus: true)},
          child: EmbedNameField(
            name: widget.name,
            style: style,
            decoration: const InputDecoration(
              isDense: true,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              contentPadding: EdgeInsets.zero,
            ),
            onName: (name) {
              _close(refocus: true);
              widget.onRename?.call(name);
            },
            onLeave: (name) {
              if (!_typing) return;
              _close();
              widget.onRename?.call(name);
            },
          ),
        ),
      );
    }
    final words = Container(
      height: double.infinity,
      alignment: AlignmentDirectional.centerStart,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
    );
    if (widget.onRename == null) return Tooltip(message: widget.hint ?? '', child: words);
    return Tooltip(
      message: 'Rename ${widget.name}',
      excludeFromSemantics: true,
      waitDuration: const Duration(milliseconds: 800),
      child: Semantics(
        onTapHint: 'rename',
        onTap: _type,
        child: FocusableActionDetector(
          actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
            _type();
            return null;
          })},
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: _type,
            child: words,
          ),
        ),
      ),
    );
  }
}

class EmbedNameField extends StatefulWidget {
  const EmbedNameField({super.key, required this.name, required this.onName, this.onLeave, this.style, this.decoration = const InputDecoration()});

  final String name;
  final ValueChanged<String> onName;
  final ValueChanged<String>? onLeave;
  final TextStyle? style;
  final InputDecoration decoration;

  @override
  State<EmbedNameField> createState() => EmbedNameFieldState();
}

class EmbedNameFieldState extends State<EmbedNameField> {
  late final _text = TextEditingController(text: widget.name)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.name.length);
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus
      ..addListener(() {
        if (!_focus.hasFocus) widget.onLeave?.call(_text.text);
      })
      ..requestFocus();
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void submit() => widget.onName(_text.text);

  @override
  Widget build(BuildContext context) => DefaultTextEditingShortcuts(
    child: TextField(
      key: const ValueKey('embed-name-field'),
      controller: _text,
      focusNode: _focus,
      textInputAction: TextInputAction.done,
      style: widget.style,
      decoration: widget.decoration,
      onTapOutside: widget.onLeave == null ? null : (_) => _focus.unfocus(),
      onSubmitted: (_) => submit(),
    ),
  );
}
