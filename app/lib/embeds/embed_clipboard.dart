import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, listEquals;
import 'package:flutter/services.dart';
import 'package:super_clipboard/super_clipboard.dart';

import '../src/rust/api.dart' show SkipReason;
import 'add_images.dart';

const _discoveryChannel = MethodChannel('canvelis/clipboard');
const _tokenFormat = CustomValueFormat<Uint8List>(
  applicationId: 'com.canvelis.clipboard-token',
);
const _gnomeFiles = SimpleValueFormat<Uint8List>(
  linux: SimplePlatformCodec(formats: ['x-special/gnome-copied-files']),
);
const _imageFormats = [Formats.png, Formats.jpeg];
const _clipboardTimeout = Duration(seconds: 5);

Future<void> offerSelectedText(String text) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.linux) return;
  try {
    await _discoveryChannel.invokeMethod<void>('selectText', text);
  } on MissingPluginException {
    return;
  }
}

abstract interface class PageClipboard {
  Future<void> writePageText(String text, Uint8List token);
  Future<(String, Uint8List?)?> readPageText();
}

class EmbedClipboard implements PageClipboard {
  static const _pageToken = CustomValueFormat<Uint8List>(applicationId: 'com.canvelis.page-images');

  @override
  Future<void> writePageText(String text, Uint8List token) {
    final item = DataWriterItem()..add(Formats.plainText(text))..add(_pageToken(token));
    return write([item]).timeout(_clipboardTimeout);
  }

  @override
  Future<(String, Uint8List?)?> readPageText() async {
    final reader = await read().timeout(_clipboardTimeout);
    final item = reader?.items.firstOrNull;
    if (item == null || !item.canProvide(_pageToken) || !item.canProvide(Formats.plainText)) return null;
    final token = await item.readValue(_pageToken).timeout(_clipboardTimeout);
    final text = await item.readValue(Formats.plainText).timeout(_clipboardTimeout);
    return text == null ? null : (text, token);
  }

  Future<bool> isEmpty() async {
    final reader = await read().timeout(_clipboardTimeout);
    return reader != null && reader.items.isEmpty;
  }

  static const maxImageBytes = 50 << 20;

  EmbedClipboard({
    required this.findFormats,
    required this.read,
    required this.write,
  });

  static Future<bool> systemAvailable() async {
    if (kIsWeb) return false;
    if (defaultTargetPlatform != TargetPlatform.linux) return true;
    try {
      return await _discoveryChannel.invokeMethod<bool>('isAvailable') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static final system = EmbedClipboard(
    findFormats: () async =>
        await _discoveryChannel.invokeListMethod<String>('availableFormats') ??
        [],
    read: () async => await SystemClipboard.instance?.read(),
    write: (items) async {
      final clipboard = SystemClipboard.instance;
      if (clipboard == null) throw MissingPluginException();
      await clipboard.write(items);
    },
  );

  final Future<List<String>> Function() findFormats;
  final Future<ClipboardReader?> Function() read;
  final Future<void> Function(List<DataWriterItem>) write;

  Uint8List? _token;
  Future<void> _writing = Future.value();

  Future<bool> canPaste({required bool internal, bool text = true}) async {
    if (internal) return true;
    try {
      if (defaultTargetPlatform != TargetPlatform.linux) {
        if (text && await Clipboard.hasStrings().timeout(_clipboardTimeout)) {
          return true;
        }
        final reader = await read().timeout(_clipboardTimeout);
        return reader != null && _imageFormats.any(reader.canProvide);
      }
      final formats = await findFormats().timeout(_clipboardTimeout);
      return formats.any(
        (format) =>
            text && (format == 'UTF8_STRING' || format.startsWith('text/plain')) ||
            _imageFormats.any(
              (image) => image.receiverFormats.contains(format),
            ) ||
            _gnomeFiles.codec.decodingFormats.contains(format) ||
            Formats.fileUri.codec.decodingFormats.contains(format),
      );
    } catch (_) {
      return false;
    }
  }

  Future<void> copyPng(Uint8List bytes, bool Function() active) async {
    if (bytes.isEmpty || bytes.length > maxImageBytes) throw ArgumentError.value(bytes.length);
    await _writing;
    if (!active()) return;
    await write([DataWriterItem()..add(Formats.png(bytes))]);
    _token = null;
  }

  Future<void> copied() {
    final random = Random.secure();
    final token = _token = Uint8List.fromList(
      List.generate(16, (_) => random.nextInt(256)),
    );
    _writing = _writing.then((_) async {
      try {
        await write([DataWriterItem()..add(_tokenFormat(token))]);
      } on Exception {
        return;
      }
    });
    return _writing;
  }

  Future<List<ImageInput>?> readPaste({
    required bool internal,
    void Function(String)? onText,
    bool images = true,
  }) async {
    final token = _token;
    try {
      await _writing.timeout(_clipboardTimeout);
      if ((!internal || token == null) &&
          (!images ||
              defaultTargetPlatform == TargetPlatform.android &&
                  await Clipboard.hasStrings().timeout(_clipboardTimeout))) {
        final data = await Clipboard.getData(
          Clipboard.kTextPlain,
        ).timeout(_clipboardTimeout);
        if (!identical(token, _token)) return const [];
        if (data?.text case final text? when text.isNotEmpty) {
          onText?.call(text);
          return const [];
        }
        return null;
      }
      final reader = await read().timeout(_clipboardTimeout);
      if (reader == null) return null;
      if (!identical(token, _token)) return const [];
      if (internal &&
          token != null &&
          listEquals(
            token,
            await reader.readValue(_tokenFormat).timeout(_clipboardTimeout),
          )) {
        return identical(token, _token) ? null : const [];
      }
      final files = await Future.wait([
        if (images)
          for (final item in reader.items)
            if (item.canProvide(Formats.fileUri))
              readLocalImagePath(item, timeout: _clipboardTimeout),
      ]);
      if (!identical(token, _token)) return const [];
      if (files.any((file) => file is ImagePath)) return files;
      if (images && files.isEmpty && reader.canProvide(_gnomeFiles)) {
        final bytes = await reader.readValue(_gnomeFiles).timeout(_clipboardTimeout);
        if (!identical(token, _token) || bytes == null) return const [];
        final lines = const LineSplitter().convert(utf8.decode(bytes));
        if (lines.isEmpty || !const {'copy', 'cut'}.contains(lines.first)) return const [];
        return [for (final line in lines.skip(1)) _localImagePath(Uri.tryParse(line))];
      }
      if (images) {
        for (final format in _imageFormats) {
          final image = await _readImage(reader, format);
          if (!identical(token, _token)) return const [];
          if (image != null) return [image];
        }
      }
      final text = await reader
          .readValue(Formats.plainText)
          .timeout(_clipboardTimeout);
      if (!identical(token, _token)) return const [];
      if (text != null && text.isNotEmpty) {
        onText?.call(text);
        return const [];
      }
      return files.isEmpty ? null : files;
    } catch (_) {
      return identical(token, _token) ? null : const [];
    }
  }
}

Future<ImageInput> readLocalImagePath(
  DataReader reader, {
  Duration? timeout,
}) async {
  final result = Completer<Uri?>();
  ReadProgress? progress;
  try {
    progress = reader.getValue(
      Formats.fileUri,
      result.complete,
      onError: (_) => result.complete(null),
    );
    if (progress == null) return const RejectedImage(SkipReason.notImage);
    final uri = timeout == null
        ? await result.future
        : await result.future.timeout(timeout);
    return _localImagePath(uri);
  } catch (_) {
    progress?.cancel();
    return const RejectedImage(SkipReason.unreadable);
  }
}

ImageInput _localImagePath(Uri? uri) {
  try {
    if (uri == null ||
        !uri.isScheme('file') ||
        uri.authority.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !uri.path.startsWith('/')) {
      return const RejectedImage(SkipReason.notImage);
    }
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    if (uri.path.startsWith('//') || windows && !RegExp(r'^/[A-Za-z]:/').hasMatch(uri.path)) {
      return const RejectedImage(SkipReason.notImage);
    }
    final path = uri.toFilePath(windows: windows);
    if (path.contains('\u0000')) {
      return const RejectedImage(SkipReason.notImage);
    }
    return ImagePath(path, transferred: true);
  } catch (_) {
    return const RejectedImage(SkipReason.unreadable);
  }
}

Future<ImageInput?> _readImage(
  ClipboardReader reader,
  FileFormat format,
) async {
  final result = Completer<ImageInput?>();
  final progress = reader.getFile(
    format,
    (file) async {
      if (result.isCompleted) return;
      try {
        if ((file.fileSize ?? 0) > EmbedClipboard.maxImageBytes) {
          result.complete(const RejectedImage(SkipReason.tooLarge));
          return;
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in file.getStream().timeout(_clipboardTimeout)) {
          if (result.isCompleted) return;
          if (chunk.length > EmbedClipboard.maxImageBytes - bytes.length) {
            result.complete(const RejectedImage(SkipReason.tooLarge));
            return;
          }
          bytes.add(chunk);
        }
        if (!result.isCompleted) {
          result.complete(bytes.isEmpty ? null : ImageBytes(bytes.takeBytes()));
        }
      } catch (_) {
        if (!result.isCompleted) result.complete(null);
      }
    },
    onError: (_) {
      if (!result.isCompleted) result.complete(null);
    },
    allowVirtualFiles: false,
    synthesizeFilesFromURIs: false,
  );
  if (progress == null) return null;
  return result.future.timeout(
    _clipboardTimeout,
    onTimeout: () {
      progress.cancel();
      if (!result.isCompleted) result.complete(null);
      return null;
    },
  );
}
