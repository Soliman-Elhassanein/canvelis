import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/client.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/adapters/web_blocking.dart';
import '../canvas/adapters/web_pages.dart';
import '../embeds/sign_in_page.dart';
import '../embeds/web_address_field.dart';
import '../keyboard_shortcuts.dart';
import '../settings.dart';
import '../performance.dart';
import 'ink_benchmark.dart';
import '../theme/app_scale.dart';
import '../theme/brand.dart';
import 'compact_switch.dart';
import '../theme/wordmark.dart';
import '../updates/app_updates.dart';
import '../updates/install_kind.dart';
import '../updates/update_platform.dart';
import '../updates/update_service.dart';
import '../updates/update_source.dart' show isTestUpdateSource;
import 'ai_settings.dart';
import 'first_run.dart';
import 'instant_dropdown.dart';
import 'message_us.dart';
import 'themes.dart';

Future<void> showSettingsSheet({
  required BuildContext context,
  required DeviceSettings initialSettings,
  required double viewportWidth,
  required Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged,
  required Future<String?> Function() onPickFolder,
  Future<String?> Function()? pickImagePath,
  WebPage Function(String) openWebsite = openWebPage,
  AppUpdates? updates,
  SettingsSection? initialSection,
  AiClient aiClient = const AiClient(),
  String visualWords = '',
}) {
  Widget buildBody(BuildContext context) => SettingsSheetContent(
    initialSettings: initialSettings,
    initialSection: initialSection,
    aiClient: aiClient,
    visualWords: visualWords,
    updates: updates,
    openWebsite: openWebsite,
    viewportWidth: viewportWidth,
    onSettingsChanged: onSettingsChanged,
    onPickFolder: onPickFolder,
    pickImagePath: pickImagePath,
    onClose: () => Navigator.of(context).pop(),
  );

  if (viewportWidth < 600) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (context) => Scaffold(
          backgroundColor: BrandTokens.of(context).surface,
          body: SafeArea(child: buildBody(context)),
        ),
      ),
    );
  }

  return showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 680),
        child: buildBody(context),
      ),
    ),
  );
}

enum SettingsSection {
  general('General', 'Canvas folder, app size', Icons.settings_outlined),
  themes('Themes', 'Light, dark and colours', Icons.palette_outlined),
  drawing('Drawing', 'Tool position, palm rejection, one finger', Icons.edit_outlined),
  keyboard('Keyboard', 'Shortcuts', Icons.keyboard_outlined),
  websites('Websites', 'Sign in', Icons.language),
  ai('AI', 'Service, model and key', Icons.auto_awesome_outlined),
  performance('Performance', 'Diagnostics, overlay and benchmark', Icons.speed_outlined),
  messageUs('Message us', 'Report a bug or request a feature', Icons.chat_bubble_outline),
  about('About', 'Version, updates', Icons.info_outline);

  const SettingsSection(this.label, this.summary, this.icon);
  final String label;
  final String summary;
  final IconData icon;
}

class SettingsSheetContent extends StatefulWidget {
  const SettingsSheetContent({
    super.key,
    required this.initialSettings,
    this.updates,
    this.initialSection,
    this.aiClient = const AiClient(),
    this.visualWords = '',
    this.openWebsite = openWebPage,
    required this.viewportWidth,
    required this.onSettingsChanged,
    required this.onPickFolder,
    this.pickImagePath,
    required this.onClose,
  });

  final DeviceSettings initialSettings;
  final WebPage Function(String) openWebsite;
  final AppUpdates? updates;
  final SettingsSection? initialSection;
  final AiClient aiClient;
  final String visualWords;
  final double viewportWidth;
  final Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged;
  final Future<String?> Function() onPickFolder;
  final Future<String?> Function()? pickImagePath;
  final VoidCallback onClose;

  @override
  State<SettingsSheetContent> createState() => _SettingsSheetContentState();
}

class _SettingsSheetContentState extends State<SettingsSheetContent> {
  late DeviceSettings _settings = widget.initialSettings;
  late DeviceSettings _lastCommitted = widget.initialSettings;
  int _saveSeq = 0;
  bool _busy = false;
  String? _error;
  String? _updateError;
  double? _draftUiScale;
  bool _draggingUiScale = false;
  late SettingsSection? _section = widget.initialSection ?? (widget.viewportWidth < 600 ? null : SettingsSection.general);
  final _recordFocus = FocusNode(debugLabel: 'record-shortcut');
  String? _listeningId;
  int? _listeningSlot;
  SingleActivator? _pendingKey;
  String? _conflictId;

  @override
  void dispose() {
    _recordFocus.dispose();
    super.dispose();
  }

  Future<void> _save(DeviceSettings next, {bool ai = false}) async {
    final seq = ++_saveSeq;
    setState(() {
      if (!ai) _settings = next;
      _error = null;
    });
    try {
      final committed = await widget.onSettingsChanged(next);
      _lastCommitted = committed;
      if (mounted && seq == _saveSeq) {
        setState(() => _settings = committed);
      }
    } catch (error) {
      if (ai) rethrow;
      if (!mounted) return;
      setState(() {
        if (seq == _saveSeq) _settings = _lastCommitted;
        _error = '$error';
      });
    }
  }

  void _saveUiScale(double nextScale) {
    final normalized = normalizeUiScale(nextScale);
    if ((normalized - _settings.uiScale).abs() < 1e-4) return;
    _save(_settings.copyWith(uiScale: normalized));
  }

  Future<void> _changeFolder() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final picked = await widget.onPickFolder();
      if (picked != null && picked.isNotEmpty) {
        await _save(_settings.copyWith(canvasFolder: picked));
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final effectiveWidth = math.min(widget.viewportWidth, MediaQuery.sizeOf(context).width);
    final phone = effectiveWidth < 600;
    final section = phone ? _section : (_section ?? SettingsSection.general);
    final content = section == null ? null : Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_error != null) ...[
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 16),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: t.desk,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: t.danger),
            ),
            child: Row(children: [
              Icon(Icons.error_outline, size: 18, color: t.danger),
              const SizedBox(width: 8),
              Expanded(child: Text(_error!, style: TextStyle(fontSize: 13, color: t.ink))),
            ]),
          ),
        ],
        ...switch (section) {
          SettingsSection.general => _general(t),
          SettingsSection.themes => [Themes(settings: _settings, save: _save, onError: (message) => setState(() => _error = message))],
          SettingsSection.drawing => _drawing(t),
          SettingsSection.keyboard => [
            Focus(
              focusNode: _recordFocus,
              onKeyEvent: _recordKey,
              includeSemantics: false,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: _keyboard(t)),
            ),
          ],
          SettingsSection.websites => _websites(t),
          SettingsSection.ai => [
            Text('Who writes the visual?', style: _heading(t)),
          ],
          SettingsSection.performance => _performance(t),
          SettingsSection.messageUs => [MessageUs(pickImagePath: widget.pickImagePath)],
          SettingsSection.about => _about(t),
        },
      ],
    );
    final page = section == null ? null : section == SettingsSection.ai
        ? AiSettings(
            key: const ValueKey('settings-page-ai'),
            header: content,
            settings: _settings,
            words: widget.visualWords,
            client: widget.aiClient,
            onSave: (next) => _save(next, ai: true),
          )
        : SingleChildScrollView(
            key: ValueKey('settings-page-${section.name}'),
            padding: const EdgeInsets.all(20),
            child: content,
          );
    return CallbackShortcuts(
      bindings: CanvelisTheme.recovery(() => _save(_settings.restoreTheme())),
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: PopScope(
          canPop: !phone || section == null,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) setState(() => _section = null);
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(phone && section != null ? 4 : 20, 12, 8, 8),
                child: Row(
                  children: [
                    if (phone && section != null)
                      IconButton(
                        tooltip: 'Back',
                        onPressed: () => setState(() => _section = null),
                        icon: Icon(Icons.arrow_back, color: t.ink, semanticLabel: 'Back to Settings'),
                      ),
                    Expanded(
                      child: Text(phone && section != null ? section.label : 'Settings',
                        style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: t.ink)),
                    ),
                    if (!phone || section == null)
                      IconButton(
                        tooltip: 'Close',
                        onPressed: widget.onClose,
                        icon: Icon(Icons.close, color: t.ink, semanticLabel: 'Close settings'),
                      ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: phone
                    ? page ?? _sectionList(t)
                    : Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        SizedBox(width: 180, child: _sectionRail(t)),
                        VerticalDivider(width: 1, color: t.line),
                        Expanded(child: page!),
                      ]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  final _address = GlobalKey<WebAddressFieldState>();

  List<Widget> _websites(BrandTokens t) {
    final note = TextStyle(fontSize: 13, height: 1.4, color: t.graphite);
    return [
      if (includesBlocking && supportsBlocking) ...[
        ListenableBuilder(
          listenable: webBlocking,
          builder: (context, _) => Column(children: [
            for (final (bit, title) in const [(1, 'Block ads'), (2, 'Block known third-party trackers'), (4, 'Hide YouTube Shorts')])
              CompactSwitchTile(
                title: Text(title, style: TextStyle(fontSize: 15, color: t.ink)),
                value: webBlocking.selected(bit),
                onChanged: (_) => webBlocking.toggle(bit),
              ),
          ]),
        ),
        Text('Use the shield in the address bar to turn these off for one website.', style: note),
        const Divider(height: 40),
      ],
      Text('Sign in to a website', style: _heading(t)),
      const SizedBox(height: 4),
      Text('Sign in here once. The website is then signed in on all your canvases.', style: note),
      const SizedBox(height: 12),
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(child: WebAddressField(
          key: _address,
          autofocus: false,
          decoration: const InputDecoration(hintText: 'Website address'),
          onAddress: (address) {
            FocusScope.of(context).unfocus();
            Navigator.of(context).push(MaterialPageRoute<void>(
              fullscreenDialog: true,
              builder: (_) => SignInPage(address: address, start: widget.openWebsite),
            ));
          },
        )),
        const SizedBox(width: 8),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(84, 48)),
          onPressed: () => _address.currentState!.submit(),
          child: const Text('Open'),
        ),
      ]),
      const SizedBox(height: 12),
      Text([
        if (defaultTargetPlatform != TargetPlatform.windows) 'Passkeys don’t work here, so choose a password or a code.',
        'Some websites don’t allow signing in inside another app.',
      ].join(' '), style: note),
    ];
  }

  TextStyle _heading(BrandTokens t) => TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink);

  List<Widget> _general(BrandTokens t) {
    final heading = _heading(t);
    return [
      Text('Canvas folder', style: heading),
      const SizedBox(height: 8),
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: t.desk,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: t.line),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _settings.canvasFolder ?? 'Not set',
                style: TextStyle(fontSize: 13, color: t.ink),
              ),
            ),
            const SizedBox(width: 8),
            Semantics(
              button: true,
              label: 'Change canvas folder',
              child: Tooltip(
                message: 'Change canvas folder',
                child: OutlinedButton(
                  onPressed: _busy ? null : _changeFolder,
                  style: OutlinedButton.styleFrom(minimumSize: const Size(76, 48)),
                  child: const Text('Change'),
                ),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 24),
      ..._appSizeControl(t, heading),
    ];
  }

  List<Widget> _appSizeControl(BrandTokens t, TextStyle heading) {
    final displayScale = normalizeUiScale(_draftUiScale ?? _settings.uiScale);
    final maxHere = AppScale.maxFor(context);
    final pct = (displayScale * 100).round();
    final maxPct = (maxHere * 100).round();
    final capped = pct > maxPct;
    final readout = capped ? '$pct% (max $maxPct% here)' : '$pct%';
    final isDefault = (displayScale - defaultUiScale).abs() < 1e-4;
    return [
      Row(
        children: [
          Text('App size', style: heading),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              readout,
              key: const ValueKey('settings-ui-scale-readout'),
              textAlign: TextAlign.end,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.ink),
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        decoration: BoxDecoration(
          color: t.desk,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: t.line),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: t.ink,
                      thumbColor: t.ink,
                      overlayColor: t.selected,
                    ),
                    child: Slider(
                      key: const ValueKey('settings-ui-scale-slider'),
                      value: displayScale,
                      min: minUiScale,
                      max: maxUiScale,
                      divisions: ((maxUiScale - minUiScale) / uiScaleStep).round(),
                      label: '$pct%',
                      semanticFormatterCallback: (value) => '${(value * 100).round()}%',
                      onChangeStart: (value) {
                        setState(() {
                          _draggingUiScale = true;
                          _draftUiScale = normalizeUiScale(value);
                        });
                      },
                      onChanged: (value) {
                        final snapped = normalizeUiScale(value);
                        if (_draggingUiScale) {
                          setState(() => _draftUiScale = snapped);
                        } else {
                          _saveUiScale(snapped);
                        }
                      },
                      onChangeEnd: (value) {
                        final snapped = normalizeUiScale(_draftUiScale ?? value);
                        setState(() {
                          _draggingUiScale = false;
                          _draftUiScale = null;
                        });
                        _saveUiScale(snapped);
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Semantics(
                  button: true,
                  label: 'Reset app size',
                  child: Tooltip(
                    message: 'Reset to 100%',
                    child: OutlinedButton(
                      key: const ValueKey('settings-ui-scale-reset'),
                      onPressed: isDefault ? null : () => _saveUiScale(defaultUiScale),
                      style: OutlinedButton.styleFrom(minimumSize: const Size(76, 48)),
                      child: const Text('Reset'),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Scales buttons, labels, panels, and settings across the app.',
              style: TextStyle(fontSize: 12, color: t.graphite),
            ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _drawing(BrandTokens t) {
    return [
      ChoiceDropdown<ToolPosition>(
        title: 'Default tool position',
        values: ToolPosition.values,
        selected: _settings.effectiveDefaultPosition,
        label: (position) => switch (position) {
          ToolPosition.left => 'Left',
          ToolPosition.right => 'Right',
          ToolPosition.top => 'Top',
          ToolPosition.bottom => 'Bottom',
        },
        onSelected: (position) => _save(_settings.copyWith(defaultToolPosition: position)),
      ),
      const SizedBox(height: 4),
      ChoiceDropdown<PdfTool>(
        title: 'Default PDF tool',
        note: 'Used in every PDF without a tool of its own',
        values: PdfTool.values,
        selected: _settings.defaultPdfTool,
        label: (tool) => tool.label,
        onSelected: (tool) => _save(_settings.copyWith(defaultPdfTool: tool)),
      ),
      const SizedBox(height: 20),
      const Divider(height: 1),
      const SizedBox(height: 8),
      Semantics(
        toggled: _settings.palmRejection,
        label: 'Palm rejection',
        child: Tooltip(
          message: 'Ignore touch while your pen is active',
          child: CompactSwitchTile(
            title: const Text(
              'Palm rejection',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
            ),
            subtitle: Text(
              'Ignore touch while your pen is near or drawing',
              style: TextStyle(fontSize: 13, color: t.graphite),
            ),
            value: _settings.palmRejection,
            onChanged: (value) => _save(_settings.copyWith(palmRejection: value)),
          ),
        ),
      ),
      OneFingerChoice(
        selected: _settings.fingerToPan,
        onSelected: (value) => _save(_settings.copyWith(fingerToPan: value)),
      ),
      Semantics(
        toggled: _settings.holdToStraighten,
        label: 'Hold to straighten',
        child: Tooltip(
          message: 'Hold the pen still at the end of a stroke to straighten it',
          child: CompactSwitchTile(
            title: const Text(
              'Hold to straighten',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
            ),
            subtitle: Text(
              'Hold the pen still at the end of a stroke to make a clean shape',
              style: TextStyle(fontSize: 13, color: t.graphite),
            ),
            value: _settings.holdToStraighten,
            onChanged: (value) => _save(_settings.copyWith(holdToStraighten: value)),
          ),
        ),
      ),
      Semantics(
        toggled: _settings.holdToErase,
        label: 'Hold still to erase',
        child: Tooltip(
          message: 'Hold the pen still before drawing to switch to the eraser',
          child: CompactSwitchTile(
            title: const Text(
              'Hold still to erase',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
            ),
            subtitle: Text(
              'Hold the pen still, then move to erase. Lift to draw again.',
              style: TextStyle(fontSize: 13, color: t.graphite),
            ),
            value: _settings.holdToErase,
            onChanged: (value) => _save(_settings.copyWith(holdToErase: value)),
          ),
        ),
      ),
    ];
  }

  List<StoredKey> _storedKeys(KeyboardShortcut shortcut) =>
      [for (final key in AppShortcuts.effective(shortcut, _settings.shortcutOverrides).keys) StoredKey.fromActivator(key)];

  static KeyboardShortcut? _shortcutById(String id) => [
    for (final (_, shortcuts) in AppShortcuts.groups) ...shortcuts,
  ].where((shortcut) => shortcut.id == id).firstOrNull;

  static bool _sameKey(SingleActivator a, SingleActivator b) =>
    a.trigger == b.trigger && a.control == b.control && a.meta == b.meta && a.alt == b.alt && a.shift == b.shift;

  static bool _sameStored(StoredKey a, StoredKey b) =>
    a.keyId == b.keyId && a.control == b.control && a.meta == b.meta && a.alt == b.alt && a.shift == b.shift;

  Iterable<KeyboardShortcut> _conflicts(String id, SingleActivator key) =>
      AppShortcuts.overlapping(id).where((other) =>
          AppShortcuts.effective(other, _settings.shortcutOverrides).keys.any((candidate) => _sameKey(candidate, key)));

  bool _canSwap(String id, List<StoredKey> slots) {
    final slot = _listeningSlot;
    if (slot == null || slot >= slots.length) return false;
    final old = slots[slot].activator;
    if (old == null || _conflicts(id, _pendingKey!).length != 1) return false;
    return !_conflicts(_conflictId!, old).any((other) => other.id != id);
  }

  void _startListening(String id, int? slot) {
    if (_listeningId == id && _listeningSlot == slot) return _stopListening();
    _listeningId = id;
    _listeningSlot = slot;
    _pendingKey = null;
    _conflictId = null;
    _recordFocus.requestFocus();
    setState(() {});
  }

  void _stopListening() {
    if (_listeningId == null) return;
    _recordFocus.unfocus();
    setState(() {
      _listeningId = null;
      _pendingKey = null;
      _conflictId = null;
    });
  }

  KeyEventResult _recordKey(FocusNode node, KeyEvent event) {
    if (_listeningId == null) return KeyEventResult.ignored;
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _stopListening();
      return KeyEventResult.handled;
    }
    final modifiers = {
      LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlRight,
      LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.shiftRight,
      LogicalKeyboardKey.altLeft, LogicalKeyboardKey.altRight,
      LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.metaRight,
    };
    if (modifiers.contains(key)) return KeyEventResult.handled;
    final pressed = SingleActivator(key,
      control: HardwareKeyboard.instance.isControlPressed,
      shift: HardwareKeyboard.instance.isShiftPressed,
      alt: HardwareKeyboard.instance.isAltPressed,
      meta: HardwareKeyboard.instance.isMetaPressed);
    final conflict = _conflicts(_listeningId!, pressed).firstOrNull?.id;
    if (conflict != null) {
      setState(() {
        _pendingKey = pressed;
        _conflictId = conflict;
      });
      return KeyEventResult.handled;
    }
    _pendingKey = pressed;
    _conflictId = null;
    _applyPending();
    return KeyEventResult.handled;
  }

  void _applyPending() {
    final shortcut = _shortcutById(_listeningId!);
    final pressed = _pendingKey;
    if (shortcut == null || pressed == null) return;
    final slot = _listeningSlot;
    final mine = _storedKeys(shortcut);
    final next = Map<String, List<StoredKey>>.from(_settings.shortcutOverrides);
    if (slot != null) {
      if (slot >= mine.length) return _stopListening();
      final old = mine[slot];
      mine[slot] = StoredKey.fromActivator(pressed);
      final conflictId = _conflictId;
      if (conflictId != null) {
        final other = _shortcutById(conflictId);
        if (other == null) return _stopListening();
        final theirs = _storedKeys(other);
        final at = theirs.indexWhere((stored) => _sameStored(stored, mine[slot]));
        if (at < 0) return _stopListening();
        theirs[at] = old;
        next[other.id] = List.unmodifiable(theirs);
      }
    } else {
      mine.add(StoredKey.fromActivator(pressed));
    }
    final unique = <StoredKey>[];
    for (final (i, stored) in mine.indexed) {
      if (mine.indexWhere((k) => _sameStored(k, stored)) == i) unique.add(stored);
    }
    next[shortcut.id] = List.unmodifiable(unique);
    _stopListening();
    _save(_settings.copyWith(shortcutOverrides: next));
  }

  List<Widget> _keyboard(BrandTokens t) {
    Widget cap(String name) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      constraints: const BoxConstraints(minWidth: 26),
      decoration: BoxDecoration(
        color: t.desk,
        borderRadius: BorderRadius.circular(6),
        border: Border(
          top: BorderSide(color: t.line), left: BorderSide(color: t.line), right: BorderSide(color: t.line),
          bottom: BorderSide(color: t.line, width: 2),
        ),
      ),
      child: Text(name, textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.ink)),
    );
    Widget joiner(String word) => Text(word, style: TextStyle(fontSize: 12, color: t.graphite));
    Widget keyRow(List<Widget> children) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      child: FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: children)),
    );
    Widget slotButton(KeyboardShortcut shortcut, int slot, SingleActivator key) => Tooltip(
      message: 'Change the ${shortcut.label} key',
      child: InkWell(
        onTap: () => _startListening(shortcut.id, slot),
        borderRadius: BorderRadius.circular(8),
        child: keyRow([
          for (final (j, name) in AppShortcuts.capNames(key).indexed) ...[if (j > 0) joiner('+'), cap(name)],
        ]),
      ),
    );
    Widget addButton(KeyboardShortcut shortcut) => Tooltip(
      message: shortcut.keys.isEmpty ? 'Add a key for ${shortcut.label}' : 'Add a second key for ${shortcut.label}',
      child: InkWell(
        onTap: () => _startListening(shortcut.id, null),
        borderRadius: BorderRadius.circular(6),
        child: keyRow([
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            constraints: const BoxConstraints(minWidth: 26),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: t.graphite),
            ),
            child: Text('+ Add', textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: t.graphite)),
          ),
        ]),
      ),
    );
    Widget row(KeyboardShortcut shortcut) {
      final keys = AppShortcuts.effective(shortcut, _settings.shortcutOverrides).keys;
      final slots = _storedKeys(shortcut);
      final listening = _listeningId == shortcut.id && _conflictId == null;
      final conflict = _listeningId == shortcut.id && _conflictId != null;
      final caps = listening
        ? keyRow([
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: t.ink, width: 2),
              ),
              child: Text('Press the keys…',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.ink)),
            ),
            const SizedBox(width: 6),
            Text('Esc cancels', style: TextStyle(fontSize: 12, color: t.graphite)),
          ])
        : Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final (i, key) in keys.indexed) ...[
                if (i > 0) joiner('or'),
                slotButton(shortcut, i, key),
              ],
              if (!conflict && slots.length < 2) ...[if (slots.isNotEmpty) joiner('or'), addButton(shortcut)],
            ],
          );
      final summary = keys
        .map((key) => AppShortcuts.capNames(key).join(' plus '))
        .join(' or ');
      return Column(children: [
        Semantics(
          label: '${shortcut.label}: $summary',
          excludeSemantics: true,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 40),
            child: Row(children: [
              Expanded(child: Text(shortcut.label, style: TextStyle(fontSize: 14, color: t.ink))),
              const SizedBox(width: 12),
              Flexible(child: Align(alignment: AlignmentDirectional.centerEnd, child: caps)),
            ]),
          ),
        ),
        if (conflict) ...[
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: t.desk,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: t.ink, width: 1.5),
            ),
            child: Row(children: [
              Expanded(child: Text(
                '${AppShortcuts.capNames(_pendingKey!).join(' + ')} is already used by '
                '${_shortcutById(_conflictId!)!.label}.',
                style: TextStyle(fontSize: 13, color: t.ink))),
              const SizedBox(width: 8),
              if (_canSwap(shortcut.id, slots))
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size(64, 36)),
                  onPressed: _applyPending,
                  child: const Text('Swap keys', style: TextStyle(fontSize: 13)))
              else
                Text('Pick another key', style: TextStyle(fontSize: 12, color: t.graphite)),
              const SizedBox(width: 6),
              OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: const Size(56, 36)),
                onPressed: _stopListening,
                child: const Text('Cancel', style: TextStyle(fontSize: 13))),
            ]),
          ),
          const SizedBox(height: 6),
        ],
        Divider(height: 1, color: t.divider),
      ]);
    }
    return [
      Text('Tap any key to change it, or + to add a second one.',
        style: TextStyle(fontSize: 13, color: t.graphite)),
      const SizedBox(height: 12),
      for (final (index, (group, shortcuts)) in AppShortcuts.groupsFor(_settings.shortcutOverrides).indexed) ...[
        if (index > 0) const SizedBox(height: 18),
        Text(group, style: _heading(t)),
        const SizedBox(height: 4),
        for (final shortcut in shortcuts) row(shortcut),
      ],
      const SizedBox(height: 20),
      Row(children: [
        OutlinedButton(
          style: OutlinedButton.styleFrom(minimumSize: const Size(150, 48)),
          onPressed: _settings.shortcutOverrides.isEmpty ? null : () {
            _stopListening();
            _save(_settings.copyWith(shortcutOverrides: const {}));
          },
          child: const Text('Restore all defaults', style: TextStyle(fontSize: 13))),
        const SizedBox(width: 10),
        Expanded(child: Text('Every shortcut goes back to its original keys.',
          style: TextStyle(fontSize: 12, color: t.graphite))),
      ]),
    ];
  }

  List<Widget> _about(BrandTokens t) => [
    const Wordmark(size: 32),
    const SizedBox(height: 6),
    Text(
      FirstRunScreen.slogan,
      style: TextStyle(fontFamily: 'InstrumentSerif', fontStyle: FontStyle.italic, fontSize: 20, color: t.ink),
    ),
    const SizedBox(height: 4),
    Text(
      'Every page has room around it, and every canvas goes deeper.',
      style: TextStyle(fontSize: 13, height: 1.45, color: t.graphite),
    ),
    if (widget.updates case final updates?) ...[
      const SizedBox(height: 20),
      ValueListenableBuilder(
        valueListenable: updates.status,
        builder: (context, status, _) => _buildUpdates(updates, status),
      ),
    ],
    ListTile(
      title: const Text('Licences'),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => showLicensePage(context: context, applicationName: 'Canvelis'),
    ),
  ];

  List<Widget> _performance(BrandTokens t) {
    final options = _settings.performance;
    void save(PerformanceOptions next) => _save(_settings.copyWith(performance: next));
    final shortcut = AppShortcuts.effective(AppShortcuts.performance, _settings.shortcutOverrides);
    final keys = AppShortcuts.display(shortcut, apple: defaultTargetPlatform == TargetPlatform.macOS);
    return [
      CompactSwitchTile(
        title: const Text('Collect diagnostics'),
        subtitle: const Text('Keep recent timings in the local failure log, even when the overlay is hidden.'),
        value: options.collect, onChanged: (value) => save(options.copyWith(collect: value)),
      ),
      CompactSwitchTile(
        title: const Text('Show overlay'),
        subtitle: keys.isEmpty ? null : Text(keys.map((key) => key.join(' + ')).join(' / ')),
        value: options.overlay, onChanged: (value) => save(options.copyWith(overlay: value)),
      ),
      const Divider(),
      for (final metric in PerformanceMetric.values)
        CheckboxListTile(
          contentPadding: EdgeInsets.zero, dense: true,
          title: Text(switch (metric) {
            PerformanceMetric.fps => 'FPS',
            PerformanceMetric.latency => 'Input latency',
            PerformanceMetric.rendering => 'Rendering time',
            PerformanceMetric.dropped => 'Missed ink slots',
          }),
          value: options.metrics.contains(metric),
          onChanged: options.metrics.length == 1 && options.metrics.contains(metric) ? null : (value) {
            final metrics = options.metrics.toSet();
            if (value == true) {
              metrics.add(metric);
            } else {
              metrics.remove(metric);
            }
            save(options.copyWith(metrics: metrics));
          },
        ),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 8, children: [
        FilledButton(onPressed: () => showBenchmark(context, run: true), child: const Text('Run benchmark')),
        TextButton(onPressed: () => showBenchmark(context, run: false), child: const Text('View last results')),
      ]),
      const SizedBox(height: 12),
      Text('The overlay shows median latency and mean drawing and raster times. A dash means unavailable. $timingNote',
        style: TextStyle(fontSize: 13, color: t.graphite)),
    ];
  }

  Widget _sectionRail(BrandTokens t) => ListView(
    padding: const EdgeInsets.all(8),
    children: [
      for (final section in SettingsSection.values)
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Semantics(
            selected: section == _section,
            child: ListTile(
              key: ValueKey('settings-tab-${section.name}'),
              minTileHeight: 48,
              contentPadding: const EdgeInsets.symmetric(horizontal: 12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              selected: section == _section,
              selectedTileColor: t.selected,
              selectedColor: t.markerText,
              iconColor: t.graphite,
              textColor: t.ink,
              leading: Icon(section.icon, size: 20),
              title: Text(section.label,
                style: TextStyle(fontSize: 14, fontWeight: section == _section ? FontWeight.w700 : FontWeight.w500)),
              onTap: () => setState(() => _section = section),
            ),
          ),
        ),
    ],
  );

  Widget _sectionList(BrandTokens t) => ListView(
    padding: const EdgeInsets.symmetric(vertical: 6),
    children: [
      for (final section in SettingsSection.values)
        ListTile(
          key: ValueKey('settings-tab-${section.name}'),
          minTileHeight: 72,
          contentPadding: const EdgeInsets.symmetric(horizontal: 20),
          leading: Icon(section.icon, color: t.graphite),
          title: Text(section.label, style: TextStyle(fontSize: 16, color: t.ink)),
          subtitle: Text(section.summary, style: TextStyle(fontSize: 13, color: t.graphite)),
          onTap: () {
            _stopListening();
            setState(() => _section = section);
          },
        ),
    ],
  );

  Future<void> _installUpdate(AppUpdates updates) async {
    setState(() => _updateError = null);
    final opened = await updates.installAvailable();
    if (!mounted || opened) return;
    final status = updates.status.value;
    setState(() {
      _updateError = switch (status) {
        UpdateReady(:final path) when updates.kind == InstallKind.linuxDeb =>
          'Open the downloaded file at $path, or run ${_debInstallCommand(path)}.',
        UpdateReady() when updates.kind == InstallKind.androidGithub =>
          'Allow installs from Canvelis, then tap Update again.',
        UpdateReady(:final path) => 'Open the downloaded file at $path.',
        _ => "Couldn’t open the update.",
      };
    });
  }

  String _debInstallCommand(String path) {
    final quoted = path.replaceAll("'", "'\\''");
    return "sudo apt install '$quoted'";
  }

  Widget _buildUpdates(AppUpdates updates, UpdateStatus status) {
    final kind = updates.kind;
    final development = kind == InstallKind.development;
    final checking = status is UpdateChecking;
    final busy = checking || status is UpdateDownloading;
    final notes = switch (status) {
      UpdateAvailable(skippedAfterFailure: false, :final notesUrl) => notesUrl,
      UpdateReady(:final notesUrl) => notesUrl,
      _ => null,
    };
    final message = _updateError ?? switch (status) {
      _ when development => 'Updates aren’t available for development builds.',
      UpdateUpToDate() => 'Canvelis is up to date.',
      UpdateAvailable(:final version, skippedAfterFailure: true) =>
        'Version $version was skipped because it couldn’t start.',
      UpdateAvailable(:final version) => 'Version $version is available.',
      UpdateReady(:final version) when kind.selfUpdating =>
        'Version $version is ready. It installs when Canvelis closes.',
      UpdateReady(:final version) => 'Version $version is ready to open.',
      UpdateDownloading(:final version, :final fraction) =>
        'Downloading $version… ${(fraction * 100).round()}%',
      UpdateFailed(:final problem, :final neededBytes) => switch (problem) {
        UpdateProblem.offline => 'Couldn’t check for updates. You’re offline.',
        UpdateProblem.unavailable => 'Couldn’t check for updates. Try again later.',
        UpdateProblem.unverified => 'Couldn’t verify the update, so it wasn’t installed.',
        UpdateProblem.noSpace =>
          'Not enough space for the update (needs ${((neededBytes ?? 0) / 1000000).ceil()} MB).',
      },
      _ => '',
    };
    final actionLabel = switch (status) {
      UpdateAvailable(skippedAfterFailure: true) => 'Try again',
      UpdateAvailable() when kind.selfUpdating => 'Install when Canvelis closes',
      UpdateAvailable() when kind == InstallKind.store => 'Open store',
      UpdateAvailable() when kind == InstallKind.androidGithub => 'Update',
      UpdateReady() when kind == InstallKind.androidGithub => 'Update',
      UpdateAvailable() => 'Download update',
      _ => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          development ? 'Development build' : 'Version ${updates.service.runningVersion}',
          key: const Key('settings-version'),
        ),
        if (isTestUpdateSource) const Text('Test update source'),
        if (message.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(message, key: const Key('settings-update-status')),
            ),
          ),
        if (status case UpdateDownloading(:final fraction))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(value: fraction),
          ),
        if (notes != null)
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
            onPressed: () async {
              final opened = await openUpdateTarget(notes.toString());
              if (mounted && !opened) setState(() => _updateError = 'Couldn’t open the release notes.');
            },
            child: const Text("What's new"),
          ),
        if (!development)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (actionLabel != null)
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: () => _installUpdate(updates),
                  child: Text(actionLabel),
                ),
              OutlinedButton(
                key: const Key('settings-check-updates'),
                style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                onPressed: busy ? null : () {
                  setState(() => _updateError = null);
                  updates.checkManually();
                },
                child: checking
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                          SizedBox(width: 8),
                          Text('Checking…'),
                        ],
                      )
                    : const Text('Check for updates'),
              ),
            ],
          ),
        if (kind.selfUpdating) ...[
          const SizedBox(height: 12),
          CompactSwitchTile(
            key: const Key('settings-auto-update'),
            title: const Text('Install updates automatically'),
            subtitle: const Text('Updates download in the background and install when Canvelis closes.'),
            value: _settings.autoUpdate,
            onChanged: (value) => _save(_settings.copyWith(autoUpdate: value)),
          ),
        ],
        if (kind == InstallKind.androidGithub && status is UpdateAvailable)
          const Text('Android will ask you to confirm the update.'),
      ],
    );
  }
}

class OneFingerChoice extends StatelessWidget {
  const OneFingerChoice({super.key, required this.selected, required this.onSelected});

  final bool selected;
  final ValueChanged<bool> onSelected;

  @override
  Widget build(BuildContext context) => ChoiceDropdown<bool>(
    title: 'One finger',
    note: 'Two fingers always move and zoom',
    values: const [false, true],
    selected: selected,
    label: (pan) => pan ? 'Move the canvas' : 'Draw',
    onSelected: onSelected,
  );
}

class ChoiceDropdown<T> extends StatelessWidget {
  const ChoiceDropdown({
    super.key,
    required this.title,
    this.note,
    required this.values,
    required this.selected,
    required this.label,
    required this.onSelected,
  });

  final String title;
  final String? note;
  final List<T> values;
  final T selected;
  final String Function(T) label;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink)),
        if (note case final note?) Text(note, style: TextStyle(fontSize: 13, color: t.graphite)),
      ],
    );
    final choice = Semantics(
      label: title,
      child: InstantDropdown<T>(
        isExpanded: true,
        value: selected,
        items: [for (final value in values) DropdownMenuItem(value: value, child: Text(label(value)))],
        onChanged: (value) => onSelected(value as T),
      ),
    );
    final scale = MediaQuery.textScalerOf(context);
    final field = SizedBox(width: scale.scale(140).clamp(140, 220), child: choice);
    return LayoutBuilder(
      builder: (context, constraints) => constraints.maxWidth < scale.scale(300)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [heading, const SizedBox(height: 4), field],
            )
          : Row(children: [Expanded(child: heading), const SizedBox(width: 8), field]),
    );
  }
}

class OptionRow<T> extends StatelessWidget {
  const OptionRow({
    super.key,
    required this.values,
    required this.selected,
    required this.label,
    required this.semanticsPrefix,
    required this.tooltipPrefix,
    required this.onSelected,
  });

  final List<T> values;
  final T selected;
  final String Function(T) label;
  final String semanticsPrefix;
  final String tooltipPrefix;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final value in values)
          Semantics(
            button: true,
            selected: value == selected,
            label: '$semanticsPrefix ${label(value)}',
            child: Tooltip(
              message: '$tooltipPrefix ${label(value)}',
              child: InkWell(
                onTap: () => onSelected(value),
                borderRadius: BorderRadius.circular(10),
                child: FocusRing(
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 72, minHeight: 48),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: value == selected ? t.selected : t.surface,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: value == selected ? t.accent : t.edge),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      label(value),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: value == selected ? FontWeight.w600 : FontWeight.w500,
                        color: t.ink,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
