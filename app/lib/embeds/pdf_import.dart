import 'dart:developer' show log;
import 'dart:io';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';

import '../canvas/adapters/pdf_reader_web.dart' if (dart.library.ffi) '../canvas/adapters/pdf_reader.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/pdf_pages.dart';
import '../screens/canvas_toast.dart' show ShowCanvasToast;
import '../src/rust/api.dart' show PdfCopyProblem, SkipReason;
import '../storage_access.dart';
import 'embed_messages.dart';
import 'pdf_sheet.dart';

typedef PickedPdf = ({String path, bool mayEdit});

Future<PickedPdf?> pickPdf() async {
  if (Platform.isAndroid) {
    final picked = await storageAccessChannel.invokeMapMethod<String, Object?>('pickPdf');
    return picked == null ? null : (path: picked['path']! as String, mayEdit: picked['mayEdit']! as bool);
  }
  final file = await openFile(acceptedTypeGroups: [
    const XTypeGroup(
      label: 'PDF',
      extensions: ['pdf'],
      mimeTypes: ['application/pdf'],
      uniformTypeIdentifiers: ['com.adobe.pdf'],
    ),
  ]);
  return file == null ? null : (path: file.path, mayEdit: Platform.isLinux || Platform.isWindows);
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
  });

  final RustEngine engine;
  final CanvasController controller;
  final BuildContext Function() context;
  final bool Function() alive;
  final ShowCanvasToast toast;
  final Rect Function() area;
  final bool Function() phone;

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
    final PickedPdf? picked;
    try {
      picked = await pickPdf();
    } catch (error, stack) {
      log('Opening the PDF picker failed', error: error, stackTrace: stack);
      if (alive()) toast("Canvelis couldn't get a PDF from the file picker.");
      return;
    }
    if (picked == null || !alive()) return;
    final (:path, :mayEdit) = picked;
    final PdfBook book;
    final int bytes;
    try {
      bytes = await File(path).length();
      book = await readPdfBook(path);
      if (book.pageCount < 1) throw const FormatException('no pages');
    } on PdfNeedsPassword {
      if (alive()) toast("That PDF is locked with a password. Canvelis can't open it.");
      return;
    } catch (error, stack) {
      log('Reading the PDF failed', error: error, stackTrace: stack);
      if (alive()) toast("Canvelis couldn't open that PDF. It may be damaged.");
      return;
    }
    if (!alive()) return;
    await showPdfSheet(
      context: context(),
      fileName: File(path).uri.pathSegments.last,
      bytes: bytes,
      book: book,
      mayEdit: mayEdit,
      onAdd: (choice) => _add(path, folder, choice),
    );
  }

  Future<void> _add(String path, String folder, PdfChoice choice) async {
    var link = path;
    if (!choice.original) {
      final copied = await engine.copyPdf(path, folder: folder);
      if (!alive()) return;
      if (copied.fileName case final fileName?) {
        link = fileName;
      } else {
        toast(switch (copied.problem!) {
          PdfCopyProblem.cannotRead => "Canvelis couldn't read that PDF.",
          PdfCopyProblem.noSpace => 'The PDF was not added. There is not enough space for a copy.',
          PdfCopyProblem.cannotWrite => "The PDF was not added. Canvelis couldn't save a copy in your Canvelis folder.",
        });
        return;
      }
    }
    final name = File(path).uri.pathSegments.last.replaceFirst(RegExp(r'\.pdf$', caseSensitive: false), '');
    final rect = pdfWindowRect(area(), phone: phone());
    final id = controller.addPdf(name, link: link, original: choice.original, pages: choice.pages,
        rect: [rect.left, rect.top, rect.width, rect.height]);
    if (id == null) toast("Canvelis couldn't add that PDF.");
  }
}

Rect pdfWindowRect(Rect area, {required bool phone}) => Rect.fromCenter(
  center: area.center,
  width: phone ? area.width : math.min(540, area.width),
  height: math.min(phone ? 532 : 500, area.height),
);
