import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';

class EmbedTitle extends StatefulWidget {
  const EmbedTitle({super.key, required this.name, required this.onRename, this.onPress});

  final String name;
  final ValueChanged<String> onRename;
  final ValueChanged<PointerDownEvent>? onPress;

  @override
  State<EmbedTitle> createState() => _EmbedTitleState();
}

class _EmbedTitleState extends State<EmbedTitle> {
  bool _typing = false;
  FocusNode? _focusBefore;

  void _type() {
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
    final style = TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: BrandTokens.of(context).ink);
    if (_typing) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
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
              widget.onRename(name);
            },
            onLeave: (name) {
              if (!_typing) return;
              _close();
              widget.onRename(name);
            },
          ),
        ),
      );
    }
    return Tooltip(
      message: '${widget.name}\nDouble-click to rename',
      excludeFromSemantics: true,
      waitDuration: const Duration(milliseconds: 800),
      child: Semantics(
        onTapHint: 'rename',
        onTap: _type,
        child: Listener(
          onPointerDown: widget.onPress,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onDoubleTap: _type,
            child: Container(
              height: double.infinity,
              alignment: AlignmentDirectional.centerStart,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(widget.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
            ),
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

Future<String?> askEmbedName(BuildContext context, String name) {
  final field = GlobalKey<EmbedNameFieldState>();
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      title: const Text('Rename'),
      content: SizedBox(
        width: 360,
        child: EmbedNameField(
          key: field,
          name: name,
          decoration: const InputDecoration(labelText: 'Name'),
          onName: (name) => Navigator.of(context).pop(name),
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(minimumSize: const Size(80, 48)),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(80, 48)),
          onPressed: () => field.currentState!.submit(),
          child: const Text('Rename'),
        ),
      ],
    ),
  );
}
