import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';

import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/canvas_controller.dart';
import '../pdf_links.dart';
import '../screens/canvas_toast.dart' show ShowCanvasToast;
import '../src/rust/api.dart' show PdfCopyProblem, SkipReason;
import '../storage_access.dart';
import 'embed_messages.dart';
import 'pdf_password.dart';
import 'pdf_sheet.dart';

typedef PickedPdf = ({String path, String? original});

Future<PickedPdf?> pickPdf() async {
  if (Platform.isAndroid) {
    final picked = await storageAccessChannel.invokeMapMethod<String, Object?>('pickPdf');
    if (picked == null) return null;
    final original = picked['original']! as String;
    return (path: picked['path']! as String, original: original.isEmpty ? null : original);
  }
  final file = await openFile(acceptedTypeGroups: [
    const XTypeGroup(
      label: 'PDF',
      extensions: ['pdf'],
      mimeTypes: ['application/pdf'],
      uniformTypeIdentifiers: ['com.adobe.pdf'],
    ),
  ]);
  return file == null ? null : (path: file.path, original: Platform.isLinux || Platform.isWindows ? file.path : null);
}

class PdfImport {
  PdfImport({
    required this.engine,
    required this.controller,
    required this.context,
    required this.alive,
    required this.toast,
    required this.area,
    required this.phone,
    required this.remember,
    required this.added,
    required this.links,
  });

  final RustEngine engine;
  final CanvasController controller;
  final BuildContext Function() context;
  final bool Function() alive;
  final ShowCanvasToast toast;
  final Rect Function() area;
  final bool Function() phone;
  final void Function(String path, String? password) remember;
  final VoidCallback added;
  final PdfLinks links;

  bool _busy = false;

  Future<void> start(String folder) async {
    if (_busy) return;
    if (engine.embedsLeft() == 0) {
      toast(addMessage(0, 1, {SkipReason.embedLimit: 1})!);
      return;
    }
    _busy = true;
    try {
      await _import(folder);
    } finally {
      _busy = false;
    }
  }

  Future<void> _import(String folder) async {
    final revision = links.revision;
    bool current() => alive() && links.revision == revision;
    final PickedPdf? picked;
    try {
      picked = await pickPdf();
    } catch (error, stack) {
      logFailure('Opening the PDF picker failed', error, stack);
      if (alive()) toast("Canvelis couldn't get a PDF from the file picker.");
      return;
    }
    if (picked == null || !current()) return;
    final (:path, :original) = picked;
    final UnlockedPdf? read;
    final int bytes;
    try {
      bytes = await File(path).length();
      read = await readPdfAskingPassword(context, current, path);
    } catch (error, stack) {
      logFailure('Reading the PDF failed', error, stack);
      if (alive()) toast("Canvelis couldn't open that PDF. It may be damaged.");
      return;
    }
    if (read == null || !current()) return;
    final (:book, :password) = read;
    await showPdfSheet(
      context: context(),
      fileName: File(path).uri.pathSegments.last,
      bytes: bytes,
      book: book,
      mayEdit: original != null,
      onAdd: (choice) => _add((path: path, original: original), folder, choice, password, current),
    );
  }

  Future<void> _add(PickedPdf picked, String folder, PdfChoice choice, String? password, bool Function() current) async {
    if (!current()) return;
    final path = picked.path;
    var link = picked.original ?? path;
    if (!choice.original) {
      final copied = await engine.copyPdf(path, folder: folder);
      if (!current()) return;
      if (copied.fileName case final fileName?) {
        link = fileName;
      } else {
        toast('The PDF was not added. ${copyProblemText(copied.problem!)}');
        return;
      }
    }
    remember(choice.original ? link : '$folder/$link', password);
    if (choice.original) link = links.picked(link);
    final name = File(path).uri.pathSegments.last.replaceFirst(RegExp(r'\.pdf$', caseSensitive: false), '');
    final rect = pdfWindowRect(area(), phone: phone());
    final id = controller.addPdf(name, link: link, original: choice.original, pages: choice.pages,
        rect: [rect.left, rect.top, rect.width, rect.height]);
    id == null ? toast("Canvelis couldn't add that PDF.") : added();
  }
}

String copyProblemText(PdfCopyProblem problem) => switch (problem) {
  PdfCopyProblem.cannotRead => "Canvelis couldn't read that PDF.",
  PdfCopyProblem.noSpace => 'There is not enough space for a copy.',
  PdfCopyProblem.cannotWrite => "Canvelis couldn't save a copy in your Canvelis folder.",
};

Rect pdfWindowRect(Rect area, {required bool phone}) => Rect.fromCenter(
  center: area.center,
  width: phone ? area.width : math.min(540, area.width),
  height: math.min(phone ? 532 : 500, area.height),
);
