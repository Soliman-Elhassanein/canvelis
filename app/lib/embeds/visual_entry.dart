import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/labels.dart';
import '../ai/service.dart';
import '../theme/brand.dart';
import 'visual_request.dart';
import 'visual_windows.dart';

class VisualEntry extends StatelessWidget {
  const VisualEntry(this.windows, this.draft, this.settings, {this.editing = false, this.scale = 1, super.key});

  final bool editing;
  final double scale;

  final VisualWindows windows;
  final VisualDraft draft;
  final VoidCallback settings;

  void _leaveField() {
    if (draft.boxFocus.context == null) return windows.focusCanvas();
    draft.boxFocus.requestFocus();
  }

  void _submit() {
    if (draft.busy) return;
    if (draft.enteringCode) return _code(draft.code.text);
    if (!draft.ready || draft.fault == AiFault.wrongKey) return settings();
    if (draft.words.text.trim().isEmpty) return;
    _leaveField();
    windows.send();
  }

  void _newline() {
    if (draft.busy) return;
    final controller = draft.enteringCode ? draft.code : draft.words;
    final value = controller.value;
    if (value.selection.isValid) controller.value = value.replaced(value.selection, '\n');
  }

  void _code(String code) {
    if (draft.busy || code.trim().isEmpty) return;
    if (utf8.encode(code).length > visualCodeBytes) {
      draft.codeError = 'Code is too long. Use up to 200 KB.';
      draft.changed();
      return;
    }
    windows.save(draft.target, code);
  }

  static final _source = RegExp(
    r'^(?:<!doctype\s+html\b|<[a-z][\w:-]*(?:\s[^>]*)?/?>'
    r'|[.#:@\w*-][^{};]*\{[^{}]*:[^{}]+\}'
    r'|(?:const|let|var)\s+[\w$]+\s*='
    r'|(?:async\s+)?function\b[^()]*\([^)]*\)\s*\{'
    r'|(?:document|window|console)\.[\w$]+\s*(?:\(|\.|=))',
    caseSensitive: false,
  );

  void _switchMode() {
    draft.enteringCode = !draft.enteringCode;
    draft.codeError = null;
    draft.wordsFocus.requestFocus();
    draft.changed();
  }

  Future<void> _paste({bool button = false}) async {
    final code = draft.enteringCode;
    String? text;
    try {
      text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } on Exception {
      text = null;
    }
    if (windows.prompt != draft || draft.busy || code != draft.enteringCode) return;
    if (!code && text != null && _source.hasMatch(text.trimLeft())) {
      _code(text);
    } else if (button) {
      _switchMode();
    } else if (text != null && text.isNotEmpty) {
      final controller = code ? draft.code : draft.words;
      final value = controller.value;
      final selection = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
      final next = value.replaced(selection, text);
      controller.value = next.copyWith(selection: TextSelection.collapsed(offset: selection.start + text.length));
      if (code) _code(next.text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final ask = draft.request('');
    final progress = draft.progress;
    final status = draft.fixing ? 'Fixing the answer' : 'Working';
    final tokens = progress?.tokens.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');
    final service = ask.service.customAddress ? draft.prefs.settings.aiAddress : aiNames[ask.service]!;
    final model = '$service · ${ask.model.split('/').last}';
    final code = !editing && draft.enteringCode;
    final label = editing
        ? 'What should change?'
        : code
        ? 'Paste HTML / CSS / JS'
        : 'Describe a visual...';
    final needsSettings = !draft.ready || draft.fault == AiFault.wrongKey;
    final failure = draft.fault;
    final error =
        (editing ? null : draft.codeError) ??
        draft.scriptError ??
        (failure == null
            ? null
            : aiFaultMessage(failure, ask.service == AiService.claude ? 'Anthropic' : aiNames[ask.service]!));
    final target = (48 / scale).clamp(48.0, 150.0);
    final note = TextStyle(color: t.ink, fontSize: 13, height: 1.35);
    final caption = Text(model, style: note, maxLines: 1, overflow: TextOverflow.ellipsis);
    Widget control(Widget child) => MetaData(metaData: #visualEntryControl, child: child);

    InputDecoration hint(String label) => InputDecoration(
      filled: false,
      hintText: label,
      hintStyle: TextStyle(color: t.ink2),
      isCollapsed: true,
      border: InputBorder.none,
      enabledBorder: InputBorder.none,
      focusedBorder: InputBorder.none,
    );
    final style = TextStyle(color: t.ink, fontSize: 15, height: 1.35);
    return Focus(
      canRequestFocus: false,
      onFocusChange: (focused) {
        if (focused) windows.ask(draft.target, focusWords: false);
      },
      child: ListenableBuilder(
        listenable: draft.wordsFocus,
        builder: (_, _) => DefaultTextEditingShortcuts(
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): _leaveField,
              if (draft.wordsFocus.hasFocus)
                for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.numpadEnter])
                  SingleActivator(key, shift: true): _newline,
              if (draft.wordsFocus.hasFocus)
                for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.numpadEnter])
                  SingleActivator(key, includeRepeats: false): _submit,
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    key: const ValueKey('visual-input'),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: draft.wordsFocus.hasFocus ? t.markerText : t.line),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: control(Actions(
                      actions: {
                        if (!editing && !draft.busy)
                          PasteTextIntent: CallbackAction<PasteTextIntent>(onInvoke: (_) => _paste()),
                      },
                      child: Semantics(
                        label: label,
                        child: TextField(
                          key: ValueKey(code ? 'visual-code' : 'visual-words'),
                          focusNode: draft.wordsFocus,
                          controller: code ? draft.code : draft.words,
                          readOnly: draft.busy,
                          minLines: error == null ? 2 : 1,
                          maxLines: 3,
                          style: style,
                          autocorrect: !code,
                          enableSuggestions: !code,
                          smartDashesType: code ? SmartDashesType.disabled : null,
                          smartQuotesType: code ? SmartQuotesType.disabled : null,
                          decoration: hint(
                            label,
                          ).copyWith(contentPadding: EdgeInsets.symmetric(vertical: error == null ? 10 : 8)),
                          onTapOutside: (_) => windows.focusCanvas(),
                          textInputAction: code ? TextInputAction.done : TextInputAction.send,
                          onSubmitted: (_) => _submit(),
                          onChanged: (_) {
                            draft.codeError = null;
                            draft.changed();
                          },
                          contextMenuBuilder: (_, state) => AdaptiveTextSelectionToolbar.buttonItems(
                            anchors: state.contextMenuAnchors,
                            buttonItems: [
                              for (final item in state.contextMenuButtonItems)
                                if (!editing && item.type == ContextMenuButtonType.paste)
                                  ContextMenuButtonItem(
                                    type: item.type,
                                    onPressed: () {
                                      state.hideToolbar();
                                      _paste();
                                    },
                                  )
                                else
                                  item,
                            ],
                          ),
                        ),
                      ),
                    )),
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: editing ? 0 : 11),
                    child: Row(
                      children: [
                        if (draft.busy) ...[
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                caption,
                                const SizedBox(height: 3),
                                Text(
                                  '$status · ${draft.seconds} s${progress == null || progress.tokens == 0 ? '' : ' · ${progress.estimated ? 'about ' : ''}$tokens tokens'}',
                                  style: note.copyWith(color: t.ink2),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                          control(TextButton(
                            style: TextButton.styleFrom(minimumSize: Size(target, target), foregroundColor: t.ink),
                            onPressed: draft.stop,
                            child: const Text('Stop'),
                          )),
                        ] else ...[
                          if (!editing)
                            control(TextButton.icon(
                              style: TextButton.styleFrom(
                                foregroundColor: t.ink2,
                                minimumSize: Size(target, target),
                                padding: const EdgeInsets.symmetric(horizontal: 6),
                              ),
                              icon: Icon(code ? Icons.edit_outlined : Icons.code, size: 20),
                              label: Text(code ? 'Describe' : 'Paste code'),
                              onPressed: code ? _switchMode : () => _paste(button: true),
                            )),
                          if (editing) ...[
                            Expanded(
                              child: TextButton(
                                onPressed: settings,
                                style: TextButton.styleFrom(
                                  minimumSize: Size(target, target),
                                  padding: const EdgeInsets.symmetric(horizontal: 2),
                                ),
                                child: needsSettings
                                    ? const Text('AI settings')
                                    : Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Flexible(child: caption),
                                          const Icon(Icons.expand_more, size: 18),
                                        ],
                                      ),
                              ),
                            ),
                            IconButton(
                              constraints: BoxConstraints.tightFor(width: target, height: target),
                              onPressed: windows.closePrompt,
                              tooltip: 'Close prompt',
                              icon: const Icon(Icons.close, size: 19),
                            ),
                          ] else
                            const Spacer(),
                          control(IconButton(
                            tooltip: 'Generate visual',
                            constraints: BoxConstraints.tightFor(width: target, height: target),
                            onPressed: editing && needsSettings ? null : _submit,
                            padding: const EdgeInsets.all(6),
                            icon: CircleAvatar(
                              radius: 18,
                              backgroundColor: t.actionFill,
                              child: Icon(Icons.arrow_upward, color: t.onAction, size: 19),
                            ),
                          )),
                        ],
                      ],
                    ),
                  ),
                  if (!draft.busy && error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        error,
                        style: note.copyWith(color: t.danger),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
