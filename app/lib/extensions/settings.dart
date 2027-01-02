import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../keyboard_shortcuts.dart';
import '../kit/buttons.dart';
import '../kit/compact_switch.dart';
import '../kit/dialog.dart';
import '../kit/rows.dart';
import '../theme/brand.dart';
import 'chords.dart';
import 'contract.dart';
import 'host.dart';

String _description(ExtensionPermission permission) => switch (permission) {
  ExtensionPermission.readMap => 'Read the selected map branch',
  ExtensionPermission.editMap => 'Propose edits to the selected branch',
  ExtensionPermission.createMap => 'Propose new maps',
};

class ExtensionSettings extends StatefulWidget {
  const ExtensionSettings({super.key, required this.host, required this.pick, required this.overrides});

  final ExtensionHost host;
  final Future<String?> Function() pick;
  final Map<String, List<StoredKey>> overrides;

  @override
  State<ExtensionSettings> createState() => _ExtensionSettingsState();
}

class _ExtensionSettingsState extends State<ExtensionSettings> {
  bool _pickerAvailable = !kIsWeb && switch (defaultTargetPlatform) {
    TargetPlatform.android || TargetPlatform.linux || TargetPlatform.macOS || TargetPlatform.windows => true,
    TargetPlatform.iOS || TargetPlatform.fuchsia => false,
  };
  bool _busy = false;
  String? _problem;

  ExtensionHost get host => widget.host;

  Future<void> _perform(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      await action();
    } on ExtensionFault catch (fault) {
      _problem = fault.message;
    } catch (_) {
      _problem = 'Could not open this package.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pick() async {
    final String? folder;
    try {
      folder = await widget.pick();
    } catch (error) {
      if (error is UnimplementedError || error is UnsupportedError || error is MissingPluginException) {
        _pickerAvailable = false;
      } else {
        _problem = 'Could not open the folder picker. Try again.';
      }
      return;
    }
    if (mounted && folder != null && folder.isNotEmpty) await host.add(folder);
  }

  Future<void> _start(ExtensionPackage package, {bool reload = false}) async {
    final owner = host;
    if (reload && !await owner.refresh(package)) return;
    if (!mounted) {
      if (reload) owner.disable(package);
      return;
    }
    if (reload && !package.enabled) return;
    final asked = package.undecided;
    if (asked.isNotEmpty) {
      final answer = await askKit(
        context,
        title: Text('Permissions for ${package.name}'),
        content: Text([for (final permission in asked) _description(permission)].join('\n\n')),
        scrollable: true,
        yes: 'Allow',
        no: 'Deny',
      );
      if (!mounted || answer == null) {
        if (reload) owner.disable(package);
        return;
      }
      if (!owner.decidePermissions(package, asked, allow: answer)) {
        if (reload) {
          _problem = package.problem;
          owner.disable(package);
        }
        return;
      }
    }
    if (reload) {
      await host.start(package);
    } else {
      await host.enable(package);
    }
    if (mounted) await _conflicts(package);
  }

  Future<void> _resolve(ExtensionClaim claim) async {
    final owner = await showDialog<String>(
      context: context,
      builder: (context) => KitDialog(
        title: Text(claim.title),
        scrollable: true,
        content: SizedBox(width: 320, child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final entry in claim.owners.entries)
            KitRow(entry.value, () => Navigator.pop(context, entry.key),
                end: entry.key == claim.owner ? Icons.check : null),
        ])),
        actions: [KitAction('Cancel', () => Navigator.pop(context))],
      ),
    );
    if (mounted && owner != null) host.decide(claim, owner);
  }

  Future<void> _conflicts(ExtensionPackage package) async {
    for (final claim in host.claims(package, widget.overrides)) {
      if (mounted && !claim.settled) await _resolve(claim);
    }
  }

  Future<void> _record(ExtensionPackage package, ExtensionCommand command) async {
    final key = await showDialog<StoredKey>(
      context: context,
      builder: (context) => Focus(
        autofocus: true,
        onKeyEvent: (_, event) {
          final code = event.logicalKey;
          if (event is! KeyDownEvent || !extensionKeyAllowed(code)) return KeyEventResult.ignored;
          final keyboard = HardwareKeyboard.instance;
          Navigator.pop(context, StoredKey(
            keyId: code.keyId,
            control: keyboard.isControlPressed,
            meta: keyboard.isMetaPressed,
            shift: keyboard.isShiftPressed,
            alt: keyboard.isAltPressed,
          ));
          return KeyEventResult.handled;
        },
        child: KitDialog(
          title: Text(command.title),
          scrollable: true,
          content: const Text('Press a letter, number or function key with any modifiers.'),
          actions: [
            KitAction('Cancel', () => Navigator.pop(context)),
            KitAction('Clear', () => Navigator.pop(context, const StoredKey.none())),
          ],
        ),
      ),
    );
    if (!mounted || key == null) return;
    if (protectedChord(key)) {
      _problem = 'This shortcut is reserved for restoring the theme.';
      return;
    }
    if (key.keyId != 0 && package.commands.any((other) =>
        other != command && package.keyOf(other) != null && chordSlot(package.keyOf(other)!) == chordSlot(key))) {
      _problem = 'Another command in this package already uses this shortcut.';
      return;
    }
    host.setShortcut(package, command, key.keyId == 0 ? null : key);
    await _conflicts(package);
  }

  Future<void> _remove(ExtensionPackage package) async {
    final remove = await askKit(
      context,
      title: Text('Remove ${package.name}?'),
      content: const Text('This clears its settings. Your maps and the package folder stay in place.'),
      scrollable: true,
      yes: 'Remove',
    );
    if (mounted && remove == true) host.remove(package);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = BrandTokens.of(context);
    final heading = Theme.of(context).textTheme.titleSmall;
    return ListenableBuilder(listenable: host, builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_pickerAvailable) ...[
          KitAction('Open local package', _busy ? null : () => _perform(_pick),
              tone: KitTone.outlined, icon: const Icon(Icons.folder_open)),
          const SizedBox(height: 8),
          Text(defaultTargetPlatform == TargetPlatform.android
              ? 'Choose a folder with a manifest.json file on internal storage. Only enable packages you trust.'
              : 'Choose a folder with a manifest.json file. Only enable packages you trust.'),
        ] else
          const Text('Opening package folders is unavailable on this device.'),
        if (host.unsaved) Text('Changes to extensions could not be saved.', style: TextStyle(color: tokens.danger)),
        if (_problem case final error?) Text(error, style: TextStyle(color: tokens.danger)),
        for (final package in host.packages) ...[
          const Divider(height: 32),
          Text(package.name, style: Theme.of(context).textTheme.titleMedium),
          Text('${package.id} · ${package.version}', style: TextStyle(color: tokens.graphite)),
          CompactSwitchTile(
            title: const Text('Enabled'),
            value: package.enabled,
            onChanged: _busy ? null : (enabled) {
              if (enabled) {
                _perform(() => _start(package));
              } else {
                host.disable(package);
              }
            },
          ),
          if (package.problem case final problem?) Text(problem, style: TextStyle(color: tokens.danger)),
          if (package.requested.isNotEmpty) Text('Permissions', style: heading),
          for (final permission in package.requested)
            KitCheckRow(_description(permission), value: package.granted.contains(permission),
                change: _busy ? null : (value) => host.decidePermissions(package, {permission}, allow: value)),
          if (package.commands.isNotEmpty) Text('Shortcuts', style: heading),
          for (final command in package.commands)
            KitAction('${command.title} · ${_keyName(package.keyOf(command))}',
                _busy ? null : () => _perform(() => _record(package, command))),
          for (final claim in host.claims(package, widget.overrides))
            KitAction('${claim.title} · ${claim.owners[claim.owner]}', _busy ? null : () => _perform(() => _resolve(claim))),
          Wrap(children: [
            KitAction('Reload', _busy ? null : () => _perform(() => _start(package, reload: true))),
            KitAction('Remove', _busy ? null : () => _perform(() => _remove(package)), danger: true),
          ]),
        ],
      ],
    ));
  }

  String _keyName(StoredKey? key) => key == null ? 'Unassigned' : chordLabel(key);
}
