import 'dart:async';
import 'dart:developer' show log;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;

import '../screens/canvas_toast.dart';
import '../screens/instant_dropdown.dart';
import '../theme/brand.dart';
import 'export_choice.dart';
import 'export_runner.dart';
import 'save_target.dart';

/// Opens the Export sheet: full screen under 600 px wide, a dialog otherwise. Once an export
/// ends, the sheet closes and the result shows via [onToast] or a snack bar fallback.
///
/// [start] takes the canvas content for a choice when Export is pressed. [summary] says, for each
/// choice, whether there is anything to export, how much ink is too deep and the image size.
Future<void> showExportSheet({
  required BuildContext context,
  required double viewportWidth,
  required String canvasName,
  required bool pages,
  int pageCount = 1,
  required ExportChoice initialChoice,
  required Future<ExportSummary> Function(ExportChoice choice) summary,
  required ExportJob Function(ExportChoice choice) start,
  PickSaveLocation pickLocation = pickSaveLocation,
  String? initialDirectory,
  ShowCanvasToast? onToast,
  ValueChanged<String>? onSavedDirectory,
  Future<bool> Function(String path)? showInFolder,
}) async {
  final messenger = onToast == null ? ScaffoldMessenger.of(context) : null;
  final phone = viewportWidth < 600;
  Widget buildBody(BuildContext context) => ExportSheet(
    canvasName: canvasName,
    pages: pages,
    pageCount: pageCount,
    initialChoice: initialChoice,
    summary: summary,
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
      showInFolder: showInFolder,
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
  Future<bool> Function(String path)? showInFolder,
}) {
  final (result, job) = ended;
  if (result case ExportSaved(:final path) when !isContentUri(path)) {
    final directory = File(path).parent.path;
    if (directory.isNotEmpty && directory != '.') {
      onSavedDirectory?.call(directory);
    }
  }
  final desktopFolder = showInFolder != null || Platform.isLinux || Platform.isWindows || Platform.isMacOS;
  final (text, actionLabel, retry) = switch (result) {
    ExportSaved(:final fileName, :final path) => (
      'Exported $fileName',
      !isContentUri(path) && desktopFolder ? 'Show in folder' : null,
      false,
    ),
    ExportFailed(:final fileName, :final reason) => (_notSaved(fileName, reason), 'Try again', true),
    ExportCancelled() => ('Export cancelled', null, false),
    ExportPickerCancelled() => (null, null, false),
  };
  if (text == null) return;
  void retryExport() => unawaited(_tryAgain(
    messenger,
    job,
    pick,
    onToast: onToast,
    initialDirectory: initialDirectory,
    onSavedDirectory: onSavedDirectory,
    showInFolder: showInFolder,
  ));
  VoidCallback? onAction;
  if (retry) {
    onAction = retryExport;
  } else if (actionLabel != null && result is ExportSaved) {
    final reveal = showInFolder ?? showExportInFolder;
    onAction = () => unawaited(reveal(result.path));
  }
  if (onToast != null) {
    onToast(
      text,
      actionLabel: actionLabel,
      onAction: onAction,
    );
    return;
  }
  if (messenger == null || !messenger.mounted) return;
  messenger
    ..removeCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(text),
      duration: Duration(seconds: retry ? 10 : (onAction != null ? 6 : 4)),
      action: actionLabel != null && onAction != null
          ? SnackBarAction(label: actionLabel, onPressed: onAction)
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
  Future<bool> Function(String path)? showInFolder,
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
      showInFolder: showInFolder,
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
    showInFolder: showInFolder,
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

String _size((int, int) size) => '${_thousands(size.$1)} × ${_thousands(size.$2)} px';

enum _Phase { choosing, picking, writing }

class ExportSheet extends StatefulWidget {
  const ExportSheet({
    super.key,
    required this.canvasName,
    required this.pages,
    this.pageCount = 1,
    required this.initialChoice,
    required this.summary,
    required this.start,
    required this.pickLocation,
    this.initialDirectory,
    required this.phone,
  });

  final String canvasName;
  final bool pages;
  final int pageCount;
  final ExportChoice initialChoice;
  final Future<ExportSummary> Function(ExportChoice choice) summary;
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
  ExportSummary? _summary;
  _Phase _phase = _Phase.choosing;
  String? _writing;
  bool _showProgress = false;
  final _cancel = Completer<void>();
  late final TextEditingController _fromController;
  late final TextEditingController _toController;

  int get _maxPage => widget.pageCount < 1 ? 1 : widget.pageCount;

  bool get _showPageRange =>
      _choice.format != ExportFormat.canvelis && widget.pages && _choice.range == ExportRange.pageRange;

  ({bool valid, int from, int to}) get _pageSpan {
    final from = int.tryParse(_fromController.text.trim());
    final to = int.tryParse(_toController.text.trim());
    final valid = from != null && to != null && from >= 1 && to <= _maxPage && from <= to;
    return (valid: valid, from: from ?? 1, to: to ?? _maxPage);
  }

  bool get _rangeValid => !_showPageRange || _pageSpan.valid;

  @override
  void initState() {
    super.initState();
    final initialFrom = (widget.initialChoice.pageFrom ?? 1).clamp(1, _maxPage);
    final initialTo = (widget.initialChoice.pageTo ?? _maxPage).clamp(initialFrom, _maxPage);
    _fromController = TextEditingController(text: '$initialFrom');
    _toController = TextEditingController(text: '$initialTo');
    if (_choice.range == ExportRange.pageRange) {
      _choice = _choice.withPages(initialFrom, initialTo);
    }
    _survey();
  }

  @override
  void dispose() {
    _fromController.dispose();
    _toController.dispose();
    super.dispose();
  }

  void _choose(ExportChoice choice) {
    var next = choice;
    if (next.range == ExportRange.pageRange && widget.pages) {
      var span = _pageSpan;
      if (!span.valid) {
        _fromController.text = '1';
        _toController.text = '$_maxPage';
        span = (valid: true, from: 1, to: _maxPage);
      }
      next = next.withPages(span.from, span.to);
    }
    setState(() {
      _choice = next;
      _summary = null;
    });
    _survey();
  }

  void _onPageFieldChanged() {
    final span = _pageSpan;
    if (!span.valid) {
      setState(() {});
      return;
    }
    final next = _choice.withPages(span.from, span.to);
    if (next == _choice) {
      setState(() {});
      return;
    }
    setState(() {
      _choice = next;
      _summary = null;
    });
    _survey();
  }

  Future<void> _survey() async {
    final choice = _choice;
    ExportSummary summary;
    try {
      summary = await widget.summary(choice);
    } catch (error, stack) {
      log('Surveying the export failed', error: error, stackTrace: stack);
      summary = const ExportSummary(hasInk: true);
    }
    if (mounted && choice == _choice) setState(() => _summary = summary);
  }

  bool get _empty {
    final summary = _summary;
    if (summary == null || summary.hasInk) return false;
    return switch (_choice.format) {
      ExportFormat.canvelis => !widget.pages,
      _ => _choice.range != ExportRange.allPages && _choice.range != ExportRange.pageRange,
    };
  }

  String get _fileLine {
    final name = _choice.suggestedName(widget.canvasName);
    final summary = _summary;
    if (_showPageRange) {
      final span = _pageSpan;
      if (!span.valid) return name;
      if (_choice.format == ExportFormat.png) {
        return summary == null ? name : '$name · ${_size(summary.pngSize)}';
      }
      final count = span.to - span.from + 1;
      final word = count == 1 ? 'page' : 'pages';
      return '$name · $count $word (${span.from}–${span.to})';
    }
    if (_choice.format != ExportFormat.png || summary == null) return name;
    return '$name · ${_size(summary.pngSize)}';
  }

  /// PDF or SVG would leave out ink too deep for other apps; the Canvelis file keeps it.
  bool get _vectorLosesInk =>
      !_empty && (_summary?.deepInk ?? 0) > 0 && (_choice.format == ExportFormat.pdf || _choice.format == ExportFormat.svg);

  String? get _note {
    final summary = _summary;
    if (summary == null) return null;
    if (_empty) return 'Nothing to export here yet';
    if (summary.hasDeepEmbed && (_vectorLosesInk || _choice.format == ExportFormat.png)) {
      const warning = 'Some ink or images are too small to see in other apps. The Canvelis file keeps every detail.';
      if (_choice.format == ExportFormat.png && summary.pngLimited) {
        return '$warning\nThe image is limited to ${_size(summary.pngSize)} on this device.';
      }
      return warning;
    }
    if (_vectorLosesInk) return 'Some ink is too small to see in other apps. The Canvelis file keeps every detail.';
    final deep = summary.deepInk > 0;
    return switch (_choice.format) {
      ExportFormat.png when summary.pngLimited =>
        'The image is limited to ${_size(summary.pngSize)} on this device.',
      ExportFormat.png when deep && _choice.range != ExportRange.screen =>
        'Small, deep ink may not show in an image. PDF, SVG or the Canvelis file keep more detail.',
      _ => null,
    };
  }

  String? get _floatingNotice {
    final count = _summary?.floatingLeftOut ?? 0;
    if (_choice.format == ExportFormat.canvelis || count == 0) return null;
    return count == 1
        ? "1 floating embed won't be in this file. Pin it to include it."
        : "$count floating embeds won't be in this file. Pin them to include them.";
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
    final fileName = exportFileName(path, fallback: job.suggestedName);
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
                  child: InstantDropdown<T>(
                    key: ValueKey('export-${label.toLowerCase()}'),
                    value: value,
                    isExpanded: true,
                    items: [
                      for (final v in values)
                        DropdownMenuItem(value: v, child: Text(name(v), overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: choosing ? (v) { if (v != null) onChanged(v); } : null,
                  ),
                ),
              ),
            ]),
          ),
        );

    Widget pageField(String label, ValueKey<String> key, TextEditingController controller, String semanticLabel) =>
        Expanded(
          child: Semantics(
            label: semanticLabel,
            child: Container(
              constraints: const BoxConstraints(minHeight: 48),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: t.desk,
                border: Border.all(color: _rangeValid ? t.line : t.danger),
                borderRadius: BorderRadius.circular(7),
              ),
              child: Row(children: [
                Text(label, style: TextStyle(fontSize: 12, color: t.graphite)),
                const SizedBox(width: 4),
                Expanded(
                  child: TextField(
                    key: key,
                    controller: controller,
                    enabled: choosing,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textAlign: TextAlign.center,
                    style: text.bodyLarge?.copyWith(color: t.ink),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(vertical: 12),
                    ),
                    onChanged: (_) => _onPageFieldChanged(),
                  ),
                ),
              ]),
            ),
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
              onPressed: choosing && _summary != null && !_empty && _rangeValid ? _export : null,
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
              (f) => _choose(_choice.withFormat(f))),
            if (_choice.format != ExportFormat.canvelis)
              row<ExportRange>('Range', _choice.range,
                [for (final r in ExportRange.ready) if (r.fits(pages: widget.pages)) r], (r) => r.label,
                (r) => _choose(_choice.withRange(r))),
            if (_showPageRange)
              DecoratedBox(
                decoration: BoxDecoration(border: Border(bottom: BorderSide(color: t.line))),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  child: Row(children: [
                    Expanded(
                      flex: 10,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Pages', style: text.bodyLarge?.copyWith(color: t.ink)),
                          Text('1 to $_maxPage', style: TextStyle(fontSize: 12, color: t.graphite)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 17,
                      child: Row(children: [
                        pageField('From', const ValueKey('export-page-from'), _fromController, 'From page'),
                        const SizedBox(width: 8),
                        pageField('To', const ValueKey('export-page-to'), _toController, 'To page'),
                      ]),
                    ),
                  ]),
                ),
              ),
            if (!_rangeValid) ...[
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  'Enter pages from 1 to $_maxPage, with From before To.',
                  key: const ValueKey('export-page-range-error'),
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.danger),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Semantics(liveRegion: true, child: Text(_fileLine, style: small)),
            if (_note != null || _floatingNotice != null) ...[
              const SizedBox(height: 10),
              Semantics(
                liveRegion: true,
                child: Container(
                  key: const ValueKey('export-note'),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(color: t.desk, borderRadius: BorderRadius.circular(9)),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if (_note case final note?)
                      Text(note, style: TextStyle(fontSize: 13, height: 1.45, color: t.ink)),
                    if (_floatingNotice case final notice?)
                      Text(notice, style: TextStyle(fontSize: 13, height: 1.45, color: t.ink)),
                    if (_vectorLosesInk)
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          key: const ValueKey('export-use-canvelis'),
                          style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                          onPressed: choosing ? () => _choose(_choice.withFormat(ExportFormat.canvelis)) : null,
                          child: const Text('Use Canvelis file'),
                        ),
                      ),
                  ]),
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
