import 'package:flutter/material.dart';

import '../theme/brand.dart';
import '../theme/endless_sheet.dart';
import '../theme/wordmark.dart';

/// Shown on first run until the user picks a folder for their canvases.
class FirstRunScreen extends StatefulWidget {
  const FirstRunScreen({
    super.key,
    required this.onChooseFolder,
    this.errorMessage,
  });

  final Future<void> Function() onChooseFolder;
  final String? errorMessage;

  static const slogan = 'Write past the edge.';

  @override
  State<FirstRunScreen> createState() => _FirstRunScreenState();
}

class _FirstRunScreenState extends State<FirstRunScreen> {
  bool _busy = false;

  Future<void> _pick() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onChooseFolder();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Scaffold(
      backgroundColor: t.night,
      body: _CenteredColumn(children: [
        const EndlessSheet(key: ValueKey('first-run-logo'), size: 120, animate: true),
        const SizedBox(height: 28),
        Wordmark(size: 44, color: t.onNight),
        const SizedBox(height: 8),
        Text(
          FirstRunScreen.slogan,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontFamily: 'InstrumentSerif',
            fontStyle: FontStyle.italic,
            fontSize: 24,
            color: t.onNight.withValues(alpha: 0.85),
          ),
        ),
        const SizedBox(height: 36),
        Text(
          'Pick a folder for your canvases. They stay there as plain .cnvl files you can copy, '
          'sync and back up.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 15, height: 1.5, color: t.onNight.withValues(alpha: 0.75)),
        ),
        if (widget.errorMessage != null) ...[
          const SizedBox(height: 16),
          _ErrorNote(message: widget.errorMessage!, onDark: true),
        ],
        const SizedBox(height: 28),
        Semantics(
          button: true,
          label: 'Choose canvas folder',
          excludeSemantics: true,
          child: Tooltip(
            message: 'Choose canvas folder',
            child: FilledButton.icon(
              onPressed: _busy ? null : _pick,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.standard,
                backgroundColor: t.onNight,
                foregroundColor: t.night,
                minimumSize: const Size(double.infinity, 52),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              ),
              icon: _busy
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: t.night),
                    )
                  : const Icon(Icons.folder_open),
              label: const Text('Choose a folder'),
            ),
          ),
        ),
      ]),
    );
  }
}

/// Shown when the saved canvas folder is missing or unreadable.
class FolderUnavailableScreen extends StatefulWidget {
  const FolderUnavailableScreen({
    super.key,
    required this.folderPath,
    required this.onChooseFolder,
    this.onRetry,
    this.errorMessage,
  });

  final String folderPath;
  final Future<void> Function() onChooseFolder;
  final Future<void> Function()? onRetry;
  final String? errorMessage;

  @override
  State<FolderUnavailableScreen> createState() => _FolderUnavailableScreenState();
}

class _FolderUnavailableScreenState extends State<FolderUnavailableScreen> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Scaffold(
      backgroundColor: t.desk,
      body: _CenteredColumn(children: [
        Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(color: t.surface, borderRadius: BorderRadius.circular(16)),
          child: Icon(Icons.folder_off_outlined, size: 28, color: t.danger),
        ),
        const SizedBox(height: 20),
        Text(
          "Can't reach your canvas folder",
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: t.ink),
        ),
        const SizedBox(height: 12),
        Text(
          'Canvelis could not open this folder. Your files were not changed.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 15, height: 1.45, color: t.graphite),
        ),
        const SizedBox(height: 12),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: t.line),
          ),
          child: Text(
            widget.folderPath,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: t.ink),
          ),
        ),
        if (widget.errorMessage != null) ...[
          const SizedBox(height: 16),
          _ErrorNote(message: widget.errorMessage!),
        ],
        const SizedBox(height: 24),
        Semantics(
          button: true,
          label: 'Choose another folder',
          child: Tooltip(
            message: 'Choose another folder',
            child: FilledButton.icon(
              onPressed: _busy ? null : () => _run(widget.onChooseFolder),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.standard,
                minimumSize: const Size(200, 48),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              ),
              icon: const Icon(Icons.folder_open),
              label: const Text('Choose another folder'),
            ),
          ),
        ),
        if (widget.onRetry != null) ...[
          const SizedBox(height: 12),
          Semantics(
            button: true,
            label: 'Try again',
            child: Tooltip(
              message: 'Try again',
              child: OutlinedButton(
                onPressed: _busy ? null : () => _run(widget.onRetry!),
                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(160, 48)),
                child: const Text('Try again'),
              ),
            ),
          ),
        ],
      ]),
    );
  }
}

class _ErrorNote extends StatelessWidget {
  const _ErrorNote({required this.message, this.onDark = false});

  final String message;
  final bool onDark;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: onDark ? t.onNight.withValues(alpha: 0.08) : t.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: onDark ? t.onNight.withValues(alpha: 0.2) : t.line),
      ),
      child: Row(children: [
        Icon(Icons.error_outline, size: 18, color: onDark ? t.onNight : t.danger),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            message,
            style: TextStyle(fontSize: 13, color: onDark ? t.onNight : t.ink),
          ),
        ),
      ]),
    );
  }
}

class _CenteredColumn extends StatelessWidget {
  const _CenteredColumn({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: (constraints.maxHeight - 48).clamp(0, double.infinity)),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 400),
                child: Column(mainAxisSize: MainAxisSize.min, children: children),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
