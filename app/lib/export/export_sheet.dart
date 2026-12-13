import 'dart:async';
import 'dart:developer' show log;
import 'dart:io';

import 'package:flutter/material.dart';

import '../screens/canvas_toast.dart';
import '../theme/brand.dart';
import 'export_choice.dart';
import 'export_runner.dart';
import 'save_target.dart';

/// Opens the Export sheet: full screen under 600 px wide, a dialog otherwise. Once an export
/// ends, the sheet closes and the result shows via [onToast] or a snack bar fallback.
///
/// [start] takes the canvas content for a choice when Export is pressed. [screenHasInk] and
/// [canvasHasInk] decide whether there is anything to export; [pngSize] is the screen image size.
Future<void> showExportSheet({
  required BuildContext context,
  required double viewportWidth,
  required String canvasName,
  required bool pages,
  required ExportChoice initialChoice,
  required (int, int) pngSize,
  required bool screenHasInk,
  required bool canvasHasInk,
  required ExportJob Function(ExportChoice choice) start,
  PickSaveLocation pickLocation = pickSaveLocation,
  String? initialDirectory,
  ShowCanvasToast? onToast,
  ValueChanged<String>? onSavedDirectory,
}) async {
  final messenger = onToast == null ? ScaffoldMessenger.of(context) : null;
  final phone = viewportWidth < 600;
  Widget buildBody(BuildContext context) => ExportSheet(
    canvasName: canvasName,
    pages: pages,
    initialChoice: initialChoice,
    pngSize: pngSize,
    screenHasInk: screenHasInk,
    canvasHasInk: canvasHasInk,
    start: start,
    pickLocation: pickLocation,
    initialDirectory: initialDirectory,
    phone: phone,
  );

  final ended = phone
      ? await Navigator.of(context).push<ExportEnded>(MaterialPageRoute(
          fullscreenDialog: true,
          builder: (context) => Scaffold(
            backgroundColor: BrandTokens.of(context).surface,
            body: SafeArea(child: SingleChildScrollView(child: buildBody(context))),
          ),
        ))
      : await showDialog<ExportEnded>(
          context: context,
          builder: (context) => Dialog(
            backgroundColor: BrandTokens.of(context).surface,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 410),
              child: SingleChildScrollView(child: buildBody(context)),
            ),
          ),
        );
  if (ended != null) {
    showExportResult(
      messenger,
      ended,
      pickLocation,
      onToast: onToast,
      initialDirectory: initialDirectory,
      onSavedDirectory: onSavedDirectory,
    );
  }
}

/// How the sheet ended: the result, and the job a Try again writes once more.
typedef ExportEnded = (ExportResult, ExportJob);

/// Says how an export ended. Saved names the file; a failure gives the plain reason and
/// Try again, which asks for a place again and writes the same content; a closed picker says
/// nothing.
void showExportResult(
  ScaffoldMessengerState? messenger,
  ExportEnded ended,
  PickSaveLocation pick, {
  ShowCanvasToast? onToast,
  String? initialDirectory,
  ValueChanged<String>? onSavedDirectory,
}) {
  final (result, job) = ended;
  if (result case ExportSaved(:final path)) {
    final directory = File(path).parent.path;
    if (directory.isNotEmpty && directory != '.') {
      onSavedDirectory?.call(directory);
    }
  }
  final (text, retry) = switch (result) {
    ExportSaved(:final fileName) => ('Exported $fileName', false),
    ExportFailed(:final fileName, :final reason) => (_notSaved(fileName, reason), true),
    ExportCancelled() => ('Export cancelled', false),
    ExportPickerCancelled() => (null, false),
  };
  if (text == null) return;
  void retryExport() => unawaited(_tryAgain(
    messenger,
    job,
    pick,
    onToast: onToast,
    initialDirectory: initialDirectory,
    onSavedDirectory: onSavedDirectory,
  ));
  if (onToast != null) {
    onToast(
      text,
      actionLabel: retry ? 'Try again' : null,
      onAction: retry ? retryExport : null,
    );
    return;
  }
  if (messenger == null || !messenger.mounted) return;
  messenger
    ..removeCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(text),
      duration: Duration(seconds: retry ? 10 : 4),
      action: retry
          ? SnackBarAction(label: 'Try again', onPressed: retryExport)
          : null,
    ));
}

Future<void> _tryAgain(
  ScaffoldMessengerState? messenger,
  ExportJob job,
  PickSaveLocation pick, {
  ShowCanvasToast? onToast,
  String? initialDirectory,
  ValueChanged<String>? onSavedDirectory,
}) async {
  String? path;
  try {
    path = await pick(job.suggestedName, job.format, initialDirectory: initialDirectory);
  } catch (error, stack) {
    log('Opening the export picker failed', error: error, stackTrace: stack);
    showExportResult(
      messenger,
      (_pickerFailed(job), job),
      pick,
      onToast: onToast,
      initialDirectory: initialDirectory,
      onSavedDirectory: onSavedDirectory,
    );
    return;
  }
  if (path == null) return;
  if (onToast == null && (messenger == null || !messenger.mounted)) return;
  showExportResult(
    messenger,
    (await writeExport(job, path), job),
    pick,
    onToast: onToast,
    initialDirectory: initialDirectory,
    onSavedDirectory: onSavedDirectory,
  );
}

ExportFailed _pickerFailed(ExportJob job) =>
    ExportFailed(job.suggestedName, ExportFailReason.other);

String _notSaved(String fileName, ExportFailReason reason) {
  final why = switch (reason) {
    ExportFailReason.noSpace => ' There is not enough space.',
    ExportFailReason.noPermission => ' You do not have permission to save there.',
    ExportFailReason.placeGone => ' The place you picked is no longer there.',
    ExportFailReason.tooLarge => ' The export is too large.',
    ExportFailReason.isOpenCanvas => ' Choose a different file name.',
    ExportFailReason.other => '',
  };
  return '$fileName was not saved.$why';
}

String _thousands(int n) => n.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',');

enum _Phase { choosing, picking, writing }

class ExportSheet extends StatefulWidget {
  const ExportSheet({
    super.key,
    required this.canvasName,
    required this.pages,
    required this.initialChoice,
    required this.pngSize,
    required this.screenHasInk,
    required this.canvasHasInk,
    required this.start,
    required this.pickLocation,
    this.initialDirectory,
    required this.phone,
  });

  final String canvasName;
  final bool pages;
  final ExportChoice initialChoice;
  final (int, int) pngSize;
  final bool screenHasInk;
  final bool canvasHasInk;
  final ExportJob Function(ExportChoice choice) start;
  final PickSaveLocation pickLocation;
  final String? initialDirectory;
  final bool phone;

  @override
  State<ExportSheet> createState() => _ExportSheetState();
}

class _ExportSheetState extends State<ExportSheet> {
  static const _progressAfter = Duration(seconds: 1);

  late ExportChoice _choice = widget.initialChoice;
  _Phase _phase = _Phase.choosing;
  String? _writing;
  bool _showProgress = false;
  final _cancel = Completer<void>();

  bool get _empty => switch (_choice.format) {
    ExportFormat.canvelis => !widget.pages && !widget.canvasHasInk,
    _ => switch (_choice.range) {
      ExportRange.screen => !widget.screenHasInk,
      ExportRange.allPages => false,
      ExportRange.wholeCanvas => !widget.canvasHasInk,
    },
  };

  String get _fileLine {
    final name = _choice.suggestedName(widget.canvasName);
    if (_choice.format != ExportFormat.png) return name;
    final (w, h) = widget.pngSize;
    return '$name · ${_thousands(w)} × ${_thousands(h)} px';
  }

  Future<void> _export() async {
    final job = widget.start(_choice);
    setState(() => _phase = _Phase.picking);
    final String? path;
    try {
      path = await widget.pickLocation(
        job.suggestedName,
        job.format,
        initialDirectory: widget.initialDirectory,
      );
    } catch (error, stack) {
      log('Opening the export picker failed', error: error, stackTrace: stack);
      if (mounted) Navigator.of(context).pop<ExportEnded>((_pickerFailed(job), job));
      return;
    }
    if (!mounted) return;
    if (path == null) {
      Navigator.of(context).pop<ExportEnded>((const ExportPickerCancelled(), job));
      return;
    }
    final fileName = exportFileName(path);
    setState(() {
      _phase = _Phase.writing;
      _writing = fileName;
    });
    final progress = Timer(_progressAfter, () {
      if (mounted) setState(() => _showProgress = true);
    });
    final result = await writeExport(job, path, cancel: _cancel.future);
    progress.cancel();
    if (mounted) Navigator.of(context).pop<ExportEnded>((result, job));
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final text = Theme.of(context).textTheme;
    final choosing = _phase == _Phase.choosing;
    final small = TextStyle(fontSize: 13, height: 1.4, color: t.graphite);

    Widget row<T>(String label, T value, List<T> values, String Function(T) name, ValueChanged<T> onChanged) =>
        DecoratedBox(
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: t.line))),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9),
            child: Row(children: [
              Expanded(flex: 10, child: Text(label, style: text.bodyLarge?.copyWith(color: t.ink))),
              const SizedBox(width: 10),
              Expanded(
                flex: 17,
                child: Semantics(
                  label: label,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 48),
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    decoration: BoxDecoration(
                      color: t.desk,
                      border: Border.all(color: t.line),
                      borderRadius: BorderRadius.circular(7),
                    ),
                    child: DropdownButton<T>(
                      key: ValueKey('export-${label.toLowerCase()}'),
                      value: value,
                      isExpanded: true,
                      underline: const SizedBox.shrink(),
                      borderRadius: BorderRadius.circular(7),
                      items: [
                        for (final v in values)
                          DropdownMenuItem(value: v, child: Text(name(v), overflow: TextOverflow.ellipsis)),
                      ],
                      onChanged: choosing ? (v) { if (v != null) onChanged(v); } : null,
                    ),
                  ),
                ),
              ),
            ]),
          ),
        );

    final footer = _showProgress
        ? [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text('Exporting ${_writing ?? ''}…', style: small),
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    minHeight: 6,
                    color: t.ink,
                    backgroundColor: t.line,
                    semanticsLabel: 'Export progress',
                  ),
                ),
              ]),
            ),
            const SizedBox(width: 10),
            TextButton(
              key: const ValueKey('export-cancel'),
              onPressed: _cancel.isCompleted ? null : () => setState(() => _cancel.complete()),
              child: const Text('Cancel'),
            ),
          ]
        : [
            FilledButton(
              key: const ValueKey('export-button'),
              style: FilledButton.styleFrom(minimumSize: const Size(120, 48)),
              onPressed: choosing && !_empty ? _export : null,
              child: const Text('Export'),
            ),
          ];

    return PopScope(
      canPop: choosing,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text('Export canvas',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: t.ink)),
                ),
              ),
              if (widget.phone)
                IconButton(
                  tooltip: 'Close',
                  onPressed: choosing ? () => Navigator.of(context).maybePop() : null,
                  icon: Icon(Icons.close, color: t.ink, semanticLabel: 'Close export'),
                ),
            ]),
            const SizedBox(height: 10),
            row<ExportFormat>('Format', _choice.format, ExportFormat.ready, (f) => f.label,
              (f) => setState(() => _choice = _choice.withFormat(f))),
            if (_choice.format != ExportFormat.canvelis)
              row<ExportRange>('Range', _choice.range,
                [for (final r in ExportRange.ready) if (r.fits(pages: widget.pages)) r], (r) => r.label,
                (r) => setState(() => _choice = _choice.withRange(r))),
            const SizedBox(height: 10),
            Semantics(liveRegion: true, child: Text(_fileLine, style: small)),
            if (_empty) ...[
              const SizedBox(height: 10),
              Semantics(
                liveRegion: true,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(color: t.desk, borderRadius: BorderRadius.circular(9)),
                  child: Text('Nothing to export here yet',
                    style: TextStyle(fontSize: 13, height: 1.45, color: t.ink)),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: footer),
          ],
        ),
      ),
    );
  }
}
