import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/pdf_worker.dart';
import 'package:flutter_test/flutter_test.dart' show Fake;

Future<void> failNextPdfAppend(String path) => PdfWorker.shared.run<void>(() {
  IOOverrides.global = _FailAppend(path);
});

Future<void> clearPdfFault() => PdfWorker.shared.run<void>(() {
  IOOverrides.global = null;
});

final class _FailAppend extends IOOverrides {
  _FailAppend(this.path);

  final String path;

  @override
  File createFile(String name) {
    final file = super.createFile(name);
    return name == path ? ShortWriteFile(file, (_) => IOOverrides.global = null) : file;
  }
}

class ShortWriteFile extends Fake implements File {
  ShortWriteFile(this.target, this.afterWrite, {this.beforeTruncate, this.complete = false});

  final File target;
  final void Function()? beforeTruncate;
  final bool complete;
  final void Function(List<int> remaining) afterWrite;

  @override
  String get path => target.path;

  @override
  File get absolute => target.absolute;

  @override
  String resolveSymbolicLinksSync() => target.resolveSymbolicLinksSync();

  @override
  FileStat statSync() => target.statSync();

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) {
    final file = target.openSync(mode: mode);
    return mode == FileMode.append ? _ShortWrite(file, this) : file;
  }
}

class _ShortWrite extends Fake implements RandomAccessFile {
  _ShortWrite(this.file, this.fault);

  final RandomAccessFile file;
  final ShortWriteFile fault;

  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) {
    final limit = end ?? buffer.length;
    final split = fault.complete ? limit : start + (limit - start) ~/ 2;
    file.writeFromSync(buffer, start, split);
    file.flushSync();
    fault.afterWrite(buffer.sublist(split, limit));
    throw const FileSystemException('Simulated short write');
  }

  @override
  void lockSync([FileLock mode = FileLock.exclusive, int start = 0, int end = -1]) => file.lockSync(mode, start, end);

  @override
  int lengthSync() => file.lengthSync();

  @override
  int positionSync() => file.positionSync();

  @override
  void setPositionSync(int position) => file.setPositionSync(position);

  @override
  Uint8List readSync(int count) => file.readSync(count);

  @override
  int readIntoSync(List<int> buffer, [int start = 0, int? end]) => file.readIntoSync(buffer, start, end);

  @override
  void truncateSync(int length) {
    fault.beforeTruncate?.call();
    file.truncateSync(length);
  }

  @override
  void flushSync() => file.flushSync();

  @override
  void closeSync() => file.closeSync();
}
