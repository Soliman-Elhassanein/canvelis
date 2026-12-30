import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';

typedef PdfDigest = ({void Function(Uint8List) add, String Function() finish});

PdfDigest pdfDigest(Arena arena) {
  final native = _native?.start(arena);
  if (native != null) return native;
  final output = _Result();
  final sink = sha256.startChunkedConversion(output);
  return (add: sink.add, finish: () {
    sink.close();
    return output.value.toString();
  });
}

class _Result implements Sink<Digest> {
  late final Digest value;

  @override
  void add(Digest digest) => value = digest;

  @override
  void close() {}
}

final _native = _OpenSsl.load();

class _OpenSsl {
  static _OpenSsl? load() {
    const enabled = bool.fromEnvironment('CANVELIS_NATIVE_PDF_HASH', defaultValue: true);
    if (!Platform.isLinux || !enabled) return null;
    try {
      return _OpenSsl(DynamicLibrary.open('libcrypto.so.3'));
    } on ArgumentError {
      return null;
    }
  }

  _OpenSsl(DynamicLibrary lib)
      : create = lib.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('EVP_MD_CTX_new'),
        free = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('EVP_MD_CTX_free'),
        algorithm = lib.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('EVP_sha256'),
        init = lib.lookupFunction<Int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)>('EVP_DigestInit_ex'),
        update = lib.lookupFunction<Int Function(Pointer<Void>, Pointer<Uint8>, Size),
            int Function(Pointer<Void>, Pointer<Uint8>, int)>('EVP_DigestUpdate'),
        finish = lib.lookupFunction<Int Function(Pointer<Void>, Pointer<Uint8>, Pointer<UnsignedInt>),
            int Function(Pointer<Void>, Pointer<Uint8>, Pointer<UnsignedInt>)>('EVP_DigestFinal_ex');

  final Pointer<Void> Function() create;
  final void Function(Pointer<Void>) free;
  final Pointer<Void> Function() algorithm;
  final int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>) init;
  final int Function(Pointer<Void>, Pointer<Uint8>, int) update;
  final int Function(Pointer<Void>, Pointer<Uint8>, Pointer<UnsignedInt>) finish;

  PdfDigest? start(Arena arena) {
    final context = arena.using(create(), free);
    if (context == nullptr) return null;
    final type = algorithm();
    if (type == nullptr || init(context, type, nullptr) != 1) return null;
    const capacity = 256 * 1024;
    final buffer = arena<Uint8>(capacity);
    final bytes = buffer.asTypedList(capacity);
    return (add: (data) {
      for (var offset = 0; offset < data.length; offset += capacity) {
        final count = math.min(capacity, data.length - offset);
        bytes.setRange(0, count, data, offset);
        if (update(context, buffer, count) != 1) throw const FileSystemException('Cannot update PDF digest');
      }
    }, finish: () {
      final length = arena<UnsignedInt>();
      if (finish(context, buffer, length) != 1 || length.value != 32) throw const FileSystemException('Cannot finish PDF digest');
      return Digest(bytes.sublist(0, 32)).toString();
    });
  }
}
