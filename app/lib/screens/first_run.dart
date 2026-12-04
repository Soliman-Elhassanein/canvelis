import 'package:flutter/material.dart';

/// Shown on first run until the user picks a folder for their canvases.
class FirstRunScreen extends StatefulWidget {
  const FirstRunScreen({
    super.key,
    required this.onChooseFolder,
    this.errorMessage,
  });

  final Future<void> Function() onChooseFolder;
  final String? errorMessage;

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
    return _CenteredShellMessage(
      icon: Icons.folder_outlined,
      iconBackground: const Color(0xFFE8EAF6),
      iconColor: const Color(0xFF3F51B5),
      title: 'Choose a folder for your canvases',
      body: const [
        Text(
          'Your drawings stay as plain .cnvl files in the folder you pick.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 15, height: 1.45, color: Color(0xFF5F6368)),
        ),
      ],
      errorMessage: widget.errorMessage,
      actions: [
        Semantics(
          button: true,
          label: 'Choose canvas folder',
          child: Tooltip(
            message: 'Choose canvas folder',
            child: FilledButton.icon(
              onPressed: _busy ? null : _pick,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.standard,
                backgroundColor: const Color(0xFF3F51B5),
                foregroundColor: Colors.white,
                minimumSize: const Size(200, 48),
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              ),
              icon: _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.folder_open),
              label: const Text('Choose canvas folder'),
            ),
          ),
        ),
      ],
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
    return _CenteredShellMessage(
      icon: Icons.folder_off_outlined,
      iconBackground: const Color(0xFFFCEEEE),
      iconColor: const Color(0xFFB3261E),
      title: "Can't reach your canvas folder",
      body: [
        const Text(
          'Canvelis could not open this folder. Your files were not changed.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 15, height: 1.45, color: Color(0xFF5F6368)),
        ),
        const SizedBox(height: 12),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFFF4F4F6),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFE3E3E6)),
          ),
          child: Text(
            widget.folderPath,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13, color: Color(0xFF1D1D1F)),
          ),
        ),
      ],
      errorMessage: widget.errorMessage,
      actions: [
        Semantics(
          button: true,
          label: 'Choose another folder',
          child: Tooltip(
            message: 'Choose another folder',
            child: FilledButton.icon(
              onPressed: _busy ? null : () => _run(widget.onChooseFolder),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.standard,
                backgroundColor: const Color(0xFF3F51B5),
                foregroundColor: Colors.white,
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
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.standard,
                  foregroundColor: const Color(0xFF1D1D1F),
                  side: const BorderSide(color: Color(0xFFE3E3E6)),
                  minimumSize: const Size(160, 48),
                ),
                child: const Text('Try again'),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _CenteredShellMessage extends StatelessWidget {
  const _CenteredShellMessage({
    required this.icon,
    required this.iconBackground,
    required this.iconColor,
    required this.title,
    required this.body,
    required this.actions,
    this.errorMessage,
  });

  final IconData icon;
  final Color iconBackground;
  final Color iconColor;
  final String title;
  final List<Widget> body;
  final List<Widget> actions;
  final String? errorMessage;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: (constraints.maxHeight - 48).clamp(0, double.infinity),
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 56,
                        height: 56,
                        decoration: BoxDecoration(
                          color: iconBackground,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Icon(icon, size: 28, color: iconColor),
                      ),
                      const SizedBox(height: 20),
                      Text(
                        title,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF1D1D1F),
                        ),
                      ),
                      const SizedBox(height: 12),
                      ...body,
                      if (errorMessage != null) ...[
                        const SizedBox(height: 16),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFCEEEE),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            errorMessage!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 13, color: Color(0xFF8C1D18)),
                          ),
                        ),
                      ],
                      const SizedBox(height: 24),
                      ...actions,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
