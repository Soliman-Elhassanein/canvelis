import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path/path.dart' as p;

import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/local_store_io.dart' as platform;

const _configuredUrl = String.fromEnvironment('CANVELIS_FEEDBACK_URL');
const _maxRequest = 24 << 20;
const _maxImage = 5 << 20;
const _draftHeader = '{"version":2,"pending":';
final _keyPattern = RegExp(r'^[0-9a-f]{32}$');

enum FeedbackType { bug, feature }

enum FeedbackResult { delivered, saved, unsaved, sending }

final class FeedbackImage {
  FeedbackImage._(Uint8List bytes, this.width, this.height) : png = bytes.asUnmodifiableView();

  final Uint8List png;
  final int width;
  final int height;

  static bool fitsRgba(int width, int height) =>
      width > 0 && height > 0 && width * 4 + 1 <= (128 << 20) ~/ height;

  static Future<FeedbackImage> fromBytes(Uint8List bytes) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (!fitsRgba(descriptor.width, descriptor.height)) {
        throw const FormatException('Choose an image with fewer pixels.');
      }
      codec = await descriptor.instantiateCodec();
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw const FormatException('Could not convert this image to PNG.');
      if (data.lengthInBytes > _maxImage) {
        throw const FormatException('Choose a smaller image. Each PNG must be 5 MiB or less.');
      }
      return FeedbackImage._(Uint8List.sublistView(data), image.width, image.height);
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Choose a readable image.');
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }
}

final class FeedbackDraft {
  FeedbackDraft({
    required this.type,
    required this.message,
    this.email,
    List<FeedbackImage> images = const [],
    this.log,
    FeedbackDraft? retryOf,
  }) : images = List.unmodifiable(images),
       _savedPath = retryOf?._savedPath,
       _interruptedEdit = retryOf?._interruptedEdit;

  final FeedbackType type;
  final String message;
  final String? email;
  final List<FeedbackImage> images;
  final String? log;
  String? _savedPath;
  String? _interruptedEdit;

  Future<(Uint8List, String)> _encode() async {
    if (message.trim().isEmpty || message.runes.length > 10000) {
      throw const FormatException('Write a message of up to 10,000 characters.');
    }
    if (images.length > 4) throw const FormatException('Attach up to four images.');
    if (log != null && utf8.encode(log!).length > failureLogLimit) {
      throw const FormatException('The failure log exceeds 1 MiB. Try sending without it.');
    }
    if (log != null && hasLegacyFailures(log!)) {
      throw const FormatException('Review the current failure log before sending.');
    }
    final payload = jsonEncode({
      'type': type.name,
      'message': message,
      if (email != null && email!.trim().isNotEmpty) 'email': email!.trim(),
      'images': images.map((image) => base64Encode(image.png)).toList(),
      if (log != null) 'log': log,
    });
    final bytes = utf8.encode(payload);
    if (bytes.length > _maxRequest) {
      throw const FormatException('The encoded report exceeds 24 MiB. Remove an image or reduce the report size.');
    }
    if (_savedPath case final path?) {
      final saved = jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
      final key = saved['key'];
      if (key is String && _keyPattern.hasMatch(key) && jsonEncode(saved['draft']) == payload) {
        return (bytes, key);
      }
    }
    final random = Random.secure();
    final key = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    return (bytes, key);
  }
}

final class FeedbackClient {
  FeedbackClient({Uri? endpoint})
      : _endpoint = endpoint ?? (_configuredUrl.isEmpty ? null : Uri.tryParse(_configuredUrl)) {
    final url = _endpoint;
    if (url != null &&
        (url.scheme != 'http' ||
            (url.host != '127.0.0.1' && url.host != '::1') ||
            url.userInfo.isNotEmpty ||
            url.path != '/feedback' ||
            url.hasQuery ||
            url.hasFragment)) {
      throw ArgumentError('Feedback requires a local HTTP loopback URL ending in /feedback.');
    }
  }

  final Uri? _endpoint;
  static final _sending = <FeedbackDraft>{};
  String? _selected;

  (String?, Uri?) get draftScope => (platform.dataDirectory(), _endpoint);

  Future<String> previewLog() => previewFailureLog();

  Future<bool> _holdsDraft(String owner, String path) async {
    try {
      final target = await File(path).resolveSymbolicLinks();
      await for (final entry in Directory('/proc/$owner/fd').list(followLinks: false)) {
        if (entry is! Link) continue;
        try {
          if (await entry.target() == target) return true;
        } on PathNotFoundException {
          continue;
        }
      }
    } on FileSystemException {
      return false;
    }
    return false;
  }

  Future<FeedbackDraft?> loadDraft() async {
    final folder = platform.dataDirectory();
    if (folder == null) return null;
    final directory = Directory('$folder/feedback-drafts');
    final paths = <String>[];
    if (await directory.exists()) {
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is Directory && Platform.isLinux) {
          final owner = RegExp(r'^edit-(\d+)-').firstMatch(p.basename(entry.path));
          if (owner != null) {
            final recovered = await _recoverEdit(entry, owner[1]!);
            if (recovered != null) paths.add(recovered);
          }
        } else if (entry is File && (entry.path.endsWith('.json') || entry.path.contains('.sending-'))) {
          final legacy = RegExp(r'^\d+-(feedback-\w{6})\.sending-(\d+)$').firstMatch(p.basename(entry.path));
          if (Platform.isLinux && legacy != null) {
            final edited = File('$folder/${legacy[1]}/draft');
            if (await edited.exists()) {
              if (await _holdsDraft(legacy[2]!, edited.path)) continue;
              await edited.rename(entry.path);
            }
          }
          paths.add(entry.path);
        }
      }
      paths.sort((a, b) => b.compareTo(a));
    }
    paths.add('$folder/feedback-draft.json');
    for (final path in paths) {
      final draft = await _read(path);
      if (draft == null) continue;
      _selected = draft._savedPath = path;
      return draft;
    }
    _selected = null;
    return null;
  }

  Future<String?> _recoverEdit(Directory staging, String owner) async {
    try {
      final draft = File('${staging.path}/draft');
      final previous = File('${staging.path}/previous');
      final claimed = await previous.exists();
      if (!claimed && await Directory('/proc/$owner').exists()) return null;
      String? recovered;
      if (claimed && await draft.exists()) {
        if (await _holdsDraft(owner, draft.path)) return null;
        recovered = (await draft.rename('${staging.path}.json')).path;
      }
      await _delete(previous.path);
      await _delete(draft.path);
      await staging.delete();
      return recovered;
    } on PathNotFoundException {
      return null;
    }
  }

  Future<FeedbackDraft?> _read(String path) async {
    try {
      final bytes = await platform.readFile(path);
      if (bytes == null || bytes.isEmpty || bytes.length > _maxRequest + 128) return null;
      final saved = await Isolate.run(() => jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
      final owner = RegExp(r'\.sending-(\d+)$').firstMatch(path);
      if (owner != null && saved['pending'] != 1 &&
          (!Platform.isLinux || await _holdsDraft(owner[1]!, path))) {
        return null;
      }
      final current = saved['version'] == 2;
      final fields = current ? saved['draft'] as Map<String, dynamic> : saved;
      final images = fields['images'] as List;
      if (images.length > 4) return null;
      final log = current ? fields['log'] as String? : null;
      return FeedbackDraft(
        type: FeedbackType.values.byName(fields['type'] as String),
        message: fields['message'] as String,
        email: fields['email'] as String?,
        log: log != null && !hasLegacyFailures(log) ? log : null,
        images: [for (final image in images) await FeedbackImage.fromBytes(base64Decode(image as String))],
      );
    } on FileSystemException {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  Future<void> discardDraft() async {
    final path = _selected;
    if (path == null) return;
    await _delete(path);
    if (_selected == path) _selected = null;
  }

  Future<void> _delete(String path) async {
    try {
      await File(path).delete();
    } on PathNotFoundException {
      return;
    }
  }

  Future<(String, RandomAccessFile)> _save(String folder, Uint8List bytes, String key, FeedbackDraft draft) async {
    final previous = draft._savedPath;
    final pending = await Directory('$folder/feedback-drafts').create(recursive: true);
    final staging = await pending.createTemp('edit-$pid-');
    var claimed = false;
    final file = File('${staging.path}/draft');
    RandomAccessFile? handle;
    try {
      handle = await file.open(mode: FileMode.write);
      await handle.writeString('${_draftHeader}0,"key":"$key","draft":');
      await handle.writeFrom(bytes);
      await handle.writeString('}');
      await handle.flush();
      final id = '${DateTime.now().microsecondsSinceEpoch}-${p.basename(staging.path)}';
      final path = '${pending.path}/$id.sending-$pid';
      if (previous != null) {
        await File(previous).rename('${staging.path}/previous');
        claimed = true;
      }
      await file.rename(path);
      claimed = false;
      return (path, handle);
    } catch (_) {
      if (claimed) draft._interruptedEdit = staging.path;
      if (handle != null) {
        try {
          if (!claimed) await handle.truncate(0);
        } finally {
          await handle.close();
        }
      }
      rethrow;
    } finally {
      try {
        if (!claimed) await staging.delete(recursive: true);
      } on FileSystemException {
        logFailure('Removing the feedback staging folder failed');
      }
    }
  }

  Future<void> _clearDelivered(RandomAccessFile saved) async {
    try {
      await saved.truncate(0);
    } on FileSystemException {
      await saved.setPosition(0);
      await saved.writeFrom(Uint8List(await saved.length()));
    }
    await saved.flush();
  }

  Future<bool> _deliver(Uint8List bytes, String key) async {
    final url = _endpoint;
    if (url == null) return false;
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      return await _post(client, url, bytes, key).timeout(const Duration(seconds: 20));
    } on IOException {
      return false;
    } on TimeoutException {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> send(FeedbackDraft draft) async => await submit(draft) == FeedbackResult.delivered;

  Future<FeedbackResult> submit(FeedbackDraft draft) async {
    if (!_sending.add(draft)) return FeedbackResult.sending;
    RandomAccessFile? saved;
    try {
      if (draft._interruptedEdit case final staging?) {
        final recovered = await _recoverEdit(Directory(staging), '$pid') ?? '$staging.json';
        if (!await File(recovered).exists()) return FeedbackResult.unsaved;
        if (_selected == draft._savedPath) _selected = recovered;
        draft._savedPath = recovered;
        draft._interruptedEdit = null;
      }
      final previous = draft._savedPath;
      final (bytes, key) = await Isolate.run(draft._encode);
      final folder = platform.dataDirectory();
      if (folder == null) return FeedbackResult.unsaved;
      final (path, handle) = await _save(folder, bytes, key, draft);
      saved = handle;
      if (!await _deliver(bytes, key)) {
        await handle.setPosition(_draftHeader.length);
        await handle.writeString('1');
        await handle.flush();
        _selected = draft._savedPath = path;
        return FeedbackResult.saved;
      }
      try {
        await _clearDelivered(handle);
        await _delete(path);
      } on FileSystemException {
        logFailure('Clearing the delivered feedback draft failed');
      }
      if (_selected == previous) _selected = null;
      return FeedbackResult.delivered;
    } on IOException {
      return FeedbackResult.unsaved;
    } finally {
      try {
        await saved?.close();
      } finally {
        _sending.remove(draft);
      }
    }
  }

  Future<bool> _post(HttpClient client, Uri url, Uint8List bytes, String key) async {
    final request = await client.postUrl(url);
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.headers.set('Idempotency-Key', key);
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close();
    if (response.statusCode != HttpStatus.created) return false;
    final body = BytesBuilder();
    await for (final chunk in response) {
      if (body.length + chunk.length > 4096) return false;
      body.add(chunk);
    }
    try {
      final result = jsonDecode(utf8.decode(body.takeBytes()));
      return result is Map && result['ok'] == true;
    } on FormatException {
      return false;
    }
  }
}
