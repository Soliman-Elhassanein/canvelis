import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../src/rust/api.dart' as core;
import 'embed_messages.dart';

sealed class ImageInput {
  const ImageInput();
}

class ImagePath extends ImageInput {
  const ImagePath(this.path, {this.transferred = false});
  final String path;
  final bool transferred;
}

class ImageBytes extends ImageInput {
  const ImageBytes(this.bytes);
  final Uint8List bytes;
}

class RejectedImage extends ImageInput {
  const RejectedImage(this.reason);
  final core.SkipReason reason;
}

class AddImages {
  AddImages({this.at, this.onMessage, this.onProgress, this.onAnnounce, this.onAdded});

  static const maxImages = 20;
  static const maxProfileBytes = 8 << 20;
  static const maxStoredSide = 4096;

  final (double, double)? at;
  final void Function(String message)? onMessage;

  final void Function(String? progress)? onProgress;
  final void Function(String text)? onAnnounce;
  final void Function(List<int> ids)? onAdded;

  core.AddTicket? _ticket;
  bool _running = false;
  bool _cancelled = false;
  bool _progressShown = false;
  int _expected = 0;

  bool get cancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _hideProgress();
    if (_running) announce(addCancelledAnnouncement);
  }

  core.AddBudget capture() {
    final ticket = _ticket = core.beginAddImages(at: at);
    return core.addBudget(ticket: ticket);
  }

  Future<core.IntakeResult> intake(String path, core.AddBudget budget, Uint8List? icc) =>
      core.intakeFile(path: path, budgetLeft: budget, icc: icc);

  Future<Uint8List> inflate(Uint8List data) async {
    final out = BytesBuilder();
    var over = false;
    final sink = ZLibDecoder().startChunkedConversion(_Chunks((chunk) {
      if (over) return;
      if (out.length + chunk.length > maxProfileBytes) {
        over = true;
        out.clear();
      } else {
        out.add(chunk);
      }
    }));
    try {
      for (var i = 0; i < data.length && !over; i += 1024) {
        sink.add(Uint8List.sublistView(data, i, math.min(i + 1024, data.length)));
        if (i % (16 << 10) == 0) await Future<void>.delayed(Duration.zero);
      }
      if (!over) sink.close();
    } on FormatException {
      return Uint8List(0);
    }
    return over ? Uint8List(0) : out.takeBytes();
  }

  Future<core.IntakeResult> decode(core.DecodeImage image, core.AddBudget budget) async {
    final (pixels, width, height) = await _render(image);
    return core.finishDecoded(rgba: pixels, width: width, height: height, jpeg: image.jpeg,
        name: image.name, budgetLeft: budget);
  }

  core.AddOutcome commit(List<core.IntakeItem> items) {
    if (core.gestureActive()) {
      return core.AddOutcome(status: core.AddStatus.busy, added: Uint32List(0), skipped: const []);
    }
    return core.addImages(ticket: _ticket!, items: items);
  }

  Future<void> waitForLift() => Future<void>.delayed(const Duration(milliseconds: 100));

  void showMessage(String message) => onMessage?.call(message);

  void showProgress(bool visible) => onProgress?.call(visible ? addingMessage(_expected) : null);

  void announce(String text) => onAnnounce?.call(text);

  void added(List<int> ids) => onAdded?.call(ids);

  static Future<bool> addRendered(Future<Uint8List?> Function() render, bool Function() current) async {
    final intake = AddImages();
    try {
      final budget = intake.capture();
      final bytes = await render();
      if (bytes == null || !current()) return false;
      final item = (await intake._take(ImageBytes(bytes), budget))?.item;
      return item != null && current() && intake.commit([item]).added.length == 1;
    } finally {
      intake._ticket?.dispose();
    }
  }

  Future<void> run(List<String> paths) async {
    if (paths.isEmpty) return;
    await _run(() => [for (final path in paths) ImagePath(path)]);
  }

  Future<void> runTransfer(Future<List<ImageInput>> Function() read) => _run(read);

  Future<(core.IntakeItem, ui.Size)?> takeForMap(ImageInput input) async {
    final item = (await _take(input, core.pageImageBudget()))?.item;
    if (item == null || _cancelled) return null;
    if (input is! ImageBytes) return (item, const ui.Size(144, 108));
    final buffer = await ui.ImmutableBuffer.fromUint8List(input.bytes);
    try {
      final info = await ui.ImageDescriptor.encoded(buffer);
      try {
        final ratio = math.min(144 / info.width, 108 / info.height);
        return (item, ui.Size(info.width * ratio, info.height * ratio));
      } finally {
        info.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  Future<List<(String, int)>> takeForPage(List<ImageInput> inputs) async {
    if (inputs.isEmpty) return const [];
    var budget = core.pageImageBudget();
    final items = <core.IntakeItem>[];
    final names = <String>[];
    for (final input in inputs.take(maxImages)) {
      final core.IntakeResult? result;
      try {
        result = await _take(input, budget);
      } catch (_) {
        continue;
      }
      final item = result?.item;
      if (item == null || result == null) continue;
      items.add(item);
      names.add(switch (input) {
        ImagePath(:final path) => path.split(RegExp(r'[/\\]')).last,
        _ => 'image',
      });
      budget = core.AddBudget(
        embedsLeft: budget.embedsLeft,
        bytesLeft: math.max(0, budget.bytesLeft - result.cost),
        hashes: [...budget.hashes, result.sha256],
      );
    }
    if (items.isEmpty) return const [];
    final ids = core.registerPageImages(items: items);
    return [for (var i = 0; i < ids.length && i < names.length; i++) (names[i], ids[i])];
  }

  Future<void> _run(FutureOr<List<ImageInput>> Function() load) async {
    if (_running || _cancelled) return;
    _running = true;
    Timer? timer;
    try {
      var budget = capture();
      if (_cancelled) return;
      final pending = load();
      final inputs = pending is Future<List<ImageInput>> ? await pending : pending;
      if (_cancelled || inputs.isEmpty) return;
      _expected = math.min(inputs.length, maxImages);
      timer = Timer(const Duration(seconds: 1), () {
        if (_cancelled) return;
        _progressShown = true;
        showProgress(true);
      });
      final items = <core.IntakeItem>[];
      final skipped = <core.SkipReason, int>{};
      void skip(core.SkipReason reason) => skipped[reason] = (skipped[reason] ?? 0) + 1;
      var images = 0;
      for (final input in inputs) {
        if (_cancelled) return;
        if (images == maxImages) {
          skip(core.SkipReason.overTwenty);
          continue;
        }
        final core.IntakeResult? result;
        try {
          result = await _take(input, budget);
        } on core.SkipReason catch (reason) {
          if (reason != core.SkipReason.notImage) images++;
          skip(reason);
          continue;
        } catch (_) {
          images++;
          skip(core.SkipReason.unreadable);
          continue;
        }
        if (result == null) return;
        images++;
        final item = result.item;
        if (item == null) {
          skip(core.SkipReason.damaged);
          continue;
        }
        items.add(item);
        budget = core.AddBudget(embedsLeft: budget.embedsLeft - 1, bytesLeft: budget.bytesLeft - result.cost,
            hashes: [...budget.hashes, result.sha256]);
      }
      if (_cancelled) return;
      var added = 0;
      if (items.isNotEmpty) {
        var outcome = commit(items);
        while (outcome.status == core.AddStatus.busy) {
          await waitForLift();
          if (_cancelled) return;
          outcome = commit(items);
        }
        if (outcome.status != core.AddStatus.added) return;
        for (final (reason, count) in outcome.skipped) {
          skipped[reason] = (skipped[reason] ?? 0) + count;
        }
        added = outcome.added.length;
        if (added > 0) this.added(outcome.added);
      }
      _hideProgress();
      final message = addMessage(added, inputs.length, skipped);
      if (message != null) {
        showMessage(message);
      } else {
        announce(addedAnnouncement(added));
      }
    } finally {
      timer?.cancel();
      _hideProgress();
      _ticket?.dispose();
      _ticket = null;
    }
  }

  Future<core.IntakeResult?> _take(ImageInput input, core.AddBudget budget) async {
    if (input case ImagePath(:final path, transferred: true)) {
      if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
        throw core.SkipReason.unreadable;
      }
      if (_cancelled) return null;
    }
    Future<core.IntakeResult> read(Uint8List? icc) => switch (input) {
      ImagePath(:final path) => intake(path, budget, icc),
      ImageBytes(:final bytes) => core.intakeBytes(bytes: bytes, budgetLeft: budget, icc: icc),
      RejectedImage(:final reason) => throw reason,
    };
    var result = await read(null);
    if (_cancelled) return null;
    if (result.needsIcc case final compressed?) {
      final raw = compressed.length > maxProfileBytes ? Uint8List(0) : await inflate(compressed);
      if (_cancelled) return null;
      result = await read(raw);
      if (_cancelled) return null;
    }
    if (result.needsDecode case final image?) {
      result = await decode(image, budget);
      if (_cancelled) return null;
    }
    return result;
  }

  void _hideProgress() {
    if (!_progressShown) return;
    _progressShown = false;
    showProgress(false);
  }

  static Future<(Uint8List, int, int)> _render(core.DecodeImage source) async {
    final scale = math.min(1.0, maxStoredSide / math.max(source.width, source.height));
    final w = math.max(1, (source.width * scale).round());
    final h = math.max(1, (source.height * scale).round());
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? frame;
    ui.Image? out;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(source.bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (descriptor.width * scale).round()),
        targetHeight: math.max(1, (descriptor.height * scale).round()),
      );
      frame = (await codec.getNextFrame()).image;
      final turned = source.orientation >= 5 && source.orientation <= 8;
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder)..transform(_orientation(source.orientation, w, h));
      canvas.drawImageRect(
        frame,
        ui.Rect.fromLTWH(0, 0, frame.width.toDouble(), frame.height.toDouble()),
        ui.Rect.fromLTWH(source.offsetX * scale, source.offsetY * scale, descriptor.width * scale,
            descriptor.height * scale),
        ui.Paint()..filterQuality = ui.FilterQuality.medium,
      );
      final picture = recorder.endRecording();
      try {
        out = await picture.toImage(turned ? h : w, turned ? w : h);
      } finally {
        picture.dispose();
      }
      final data = await out.toByteData(
          format: source.jpeg ? ui.ImageByteFormat.rawRgba : ui.ImageByteFormat.png);
      return (data!.buffer.asUint8List(), out.width, out.height);
    } catch (_) {
      throw core.SkipReason.damaged;
    } finally {
      out?.dispose();
      frame?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  static Float64List _orientation(int orientation, int w, int h) {
    final (a, b, c, d, tx, ty) = switch (orientation) {
      2 => (-1.0, 0.0, 0.0, 1.0, w, 0),
      3 => (-1.0, 0.0, 0.0, -1.0, w, h),
      4 => (1.0, 0.0, 0.0, -1.0, 0, h),
      5 => (0.0, 1.0, 1.0, 0.0, 0, 0),
      6 => (0.0, 1.0, -1.0, 0.0, h, 0),
      7 => (0.0, -1.0, -1.0, 0.0, h, w),
      8 => (0.0, -1.0, 1.0, 0.0, 0, w),
      _ => (1.0, 0.0, 0.0, 1.0, 0, 0),
    };
    return Float64List.fromList(
        [a, b, 0, 0, c, d, 0, 0, 0, 0, 1, 0, tx.toDouble(), ty.toDouble(), 0, 1]);
  }
}

class _Chunks implements Sink<List<int>> {
  _Chunks(this._add);

  final void Function(List<int>) _add;

  @override
  void add(List<int> data) => _add(data);

  @override
  void close() {}
}
