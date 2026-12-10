import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../keyboard_shortcuts.dart';
import '../settings.dart';
import '../theme/brand.dart';
import '../theme/wordmark.dart';
import '../updates/app_updates.dart';
import '../updates/install_kind.dart';
import '../updates/update_platform.dart';
import '../updates/update_service.dart';
import '../updates/update_source.dart' show isTestUpdateSource;
import 'first_run.dart';

/// Opens Settings as a full-screen dialog on phones (< 600 px) and a centered dialog on wider screens.
Future<void> showSettingsSheet({
  required BuildContext context,
  required DeviceSettings initialSettings,
  required double viewportWidth,
  required Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged,
  required Future<String?> Function() onPickFolder,
  AppUpdates? updates,
}) {
  Widget buildBody(BuildContext context) => SettingsSheetContent(
    initialSettings: initialSettings,
    updates: updates,
    viewportWidth: viewportWidth,
    onSettingsChanged: onSettingsChanged,
    onPickFolder: onPickFolder,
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

/// The pages of Settings, in the order they are listed.
enum SettingsSection {
  general('General', 'Canvas folder, theme', Icons.settings_outlined),
  drawing('Drawing', 'Tool position, palm rejection, finger to pan', Icons.edit_outlined),
  keyboard('Keyboard', 'Shortcuts', Icons.keyboard_outlined),
  about('About', 'Version, updates', Icons.info_outline);

  const SettingsSection(this.label, this.summary, this.icon);
  final String label;
  final String summary;
  final IconData icon;
}

/// Interactive body of the Settings dialog/sheet.
class SettingsSheetContent extends StatefulWidget {
  const SettingsSheetContent({
    super.key,
    required this.initialSettings,
    this.updates,
    required this.viewportWidth,
    required this.onSettingsChanged,
    required this.onPickFolder,
    required this.onClose,
  });

  final DeviceSettings initialSettings;
  final AppUpdates? updates;
  final double viewportWidth;
  final Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged;
  final Future<String?> Function() onPickFolder;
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
  late SettingsSection? _section = widget.viewportWidth < 600 ? null : SettingsSection.general;

  Future<void> _save(DeviceSettings next) async {
    final seq = ++_saveSeq;
    setState(() {
      _settings = next;
      _error = null;
    });
    try {
      final committed = await widget.onSettingsChanged(next);
      _lastCommitted = committed;
      if (mounted && seq == _saveSeq) {
        setState(() => _settings = committed);
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        if (seq == _saveSeq) _settings = _lastCommitted;
        _error = '$error';
      });
    }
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
    final phone = widget.viewportWidth < 600;
    final section = _section;
    final page = section == null ? null : SingleChildScrollView(
      key: ValueKey('settings-page-${section.name}'),
      padding: const EdgeInsets.all(20),
      child: Column(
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
            SettingsSection.drawing => _drawing(t),
            SettingsSection.keyboard => _keyboard(t),
            SettingsSection.about => _about(t),
          },
        ],
      ),
    );
    return PopScope(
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
                    style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48)),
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
                    style: IconButton.styleFrom(
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(48, 48),
                    ),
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
    );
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
      Text('Theme', style: heading),
      const SizedBox(height: 8),
      OptionRow<ThemeChoice>(
        values: ThemeChoice.values,
        selected: _settings.themeChoice,
        label: (choice) => switch (choice) {
          ThemeChoice.system => 'System',
          ThemeChoice.light => 'Light',
          ThemeChoice.dark => 'Dark',
        },
        semanticsPrefix: 'Theme',
        tooltipPrefix: 'Use theme',
        onSelected: (choice) => _save(_settings.copyWith(themeChoice: choice)),
      ),
    ];
  }

  List<Widget> _drawing(BrandTokens t) {
    final heading = _heading(t);
    final activePosition = _settings.effectiveDefaultPosition(widget.viewportWidth);
    return [
      Text('Default tool position', style: heading),
      const SizedBox(height: 8),
      ToolPositionSelector(
        selected: activePosition,
        onSelected: (pos) => _save(_settings.copyWith(defaultToolPosition: pos)),
      ),
      const SizedBox(height: 20),
      const Divider(height: 1),
      const SizedBox(height: 8),
      Semantics(
        toggled: _settings.palmRejection,
        label: 'Palm rejection',
        child: Tooltip(
          message: 'Ignore touch while your pen is active',
          child: SwitchListTile(
            contentPadding: EdgeInsets.zero,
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
      Semantics(
        toggled: _settings.fingerToPan,
        label: 'Finger to pan',
        child: Tooltip(
          message: 'Pan with one finger instead of drawing',
          child: SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Finger to pan',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
            ),
            subtitle: Text(
              'Drag with one finger to move around the canvas',
              style: TextStyle(fontSize: 13, color: t.graphite),
            ),
            value: _settings.fingerToPan,
            onChanged: (value) => _save(_settings.copyWith(fingerToPan: value)),
          ),
        ),
      ),
    ];
  }

  /// Every shortcut the app binds, from the same list the Desk and canvas use.
  List<Widget> _keyboard(BrandTokens t) {
    final apple = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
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
    return [
      for (final (index, (group, shortcuts)) in AppShortcuts.groups.indexed) ...[
        if (index > 0) const SizedBox(height: 18),
        Text(group, style: _heading(t)),
        const SizedBox(height: 4),
        for (final shortcut in shortcuts) ...[
          Semantics(
            label: '${shortcut.label}: '
              '${AppShortcuts.display(shortcut, apple: apple).map((combo) => combo.join(' plus ')).join(' or ')}',
            excludeSemantics: true,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 40),
              child: Row(children: [
                Expanded(child: Text(shortcut.label, style: TextStyle(fontSize: 14, color: t.ink))),
                const SizedBox(width: 12),
                Flexible(child: Align(alignment: AlignmentDirectional.centerEnd, child: Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    for (final (i, combo) in AppShortcuts.display(shortcut, apple: apple).indexed) ...[
                      if (i > 0) joiner('or'),
                      for (final (j, name) in combo.indexed) ...[if (j > 0) joiner('+'), cap(name)],
                    ],
                  ],
                ))),
              ]),
            ),
          ),
          Divider(height: 1, color: t.line),
        ],
      ],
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
  ];

  /// Wide screens: the sections as a list on the left; the chosen one is highlighted.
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
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              selected: section == _section,
              selectedTileColor: t.desk,
              selectedColor: t.ink,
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

  /// Phones: the sections as a list with what each holds; tapping one opens its page.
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
          onTap: () => setState(() => _section = section),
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
          SwitchListTile(
            key: const Key('settings-auto-update'),
            contentPadding: EdgeInsets.zero,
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

/// Four-way toolbar placement picker shared by Settings and per-canvas options.
class ToolPositionSelector extends StatelessWidget {
  const ToolPositionSelector({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final ToolPosition selected;
  final ValueChanged<ToolPosition> onSelected;

  static String labelFor(ToolPosition position) => switch (position) {
    ToolPosition.left => 'Left',
    ToolPosition.right => 'Right',
    ToolPosition.top => 'Top',
    ToolPosition.bottom => 'Bottom',
  };

  @override
  Widget build(BuildContext context) => OptionRow<ToolPosition>(
    values: ToolPosition.values,
    selected: selected,
    label: labelFor,
    semanticsPrefix: 'Tool position',
    tooltipPrefix: 'Place tools on',
    onSelected: onSelected,
  );
}

/// A row of mutually exclusive choices, each at least 48 px tall.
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
                child: Container(
                  constraints: const BoxConstraints(minWidth: 72, minHeight: 48),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: value == selected ? t.ink : t.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: value == selected ? t.ink : t.line),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    label(value),
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: value == selected ? FontWeight.w600 : FontWeight.w500,
                      color: value == selected ? t.onInk : t.ink,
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
