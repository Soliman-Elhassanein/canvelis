import 'dart:async';
import 'dart:ui' show Offset;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, VoidCallback, defaultTargetPlatform;
import 'package:flutter/services.dart' show PlatformException;

import '../canvas/app/canvas_controller.dart';
import 'add_images.dart';
import 'embed_clipboard.dart';

class ImageIntake {
  ImageIntake({
    required this.controller,
    required this.imageCount,
    required this.alive,
    required this.announce,
    required this.toast,
    required this.hideProgress,
    required this.added,
    required this.pastedHere,
    required this.pasteText,
    required this.busyChanged,
  });

  final CanvasController controller;

  final int Function() imageCount;

  final bool Function() alive;
  final void Function(String text) announce;
  final void Function(String message, {String? actionLabel, VoidCallback? onAction, bool progress,
      Duration? duration}) toast;

  final void Function() hideProgress;

  final void Function(List<int> ids) added;

  final ({void Function() prepare, void Function() done}) pastedHere;

  final void Function(Offset, String) pasteText;
  final void Function() busyChanged;

  bool external = false;
  bool get acceptsImageDrops => external && defaultTargetPlatform == TargetPlatform.linux;
  bool get acceptsImages => acceptsImageDrops || external && defaultTargetPlatform == TargetPlatform.android;

  AddImages? _adding;
  bool get busy => _adding != null;

  Future<void> pick() async {
    const group = XTypeGroup(
      label: 'Images',
      extensions: ['png', 'jpg', 'jpeg'],
      uniformTypeIdentifiers: ['public.png', 'public.jpeg'],
    );
    try {
      final files = await openFiles(acceptedTypeGroups: [group]);
      if (files.isEmpty) return;
      await run((add) => add.run([for (final file in files) file.path]));
    } on PlatformException {
      const error = "Canvelis couldn't open the image picker.";
      toast(error);
      _announceOnLinux(error);
    }
  }

  Future<void> run(Future<void> Function(AddImages add) run, {Offset? at}) async {
    if (!alive() || _adding != null) return;
    late final AddImages add;
    add = AddImages(
      at: at == null ? null : (at.dx, at.dy),
      onMessage: (message) {
        toast(message, duration: const Duration(seconds: 9));
        _announceOnLinux(message);
      },
      onProgress: (text) {
        if (!identical(_adding, add)) return;
        if (text != null) {
          toast(text, actionLabel: 'Cancel', onAction: add.cancel, progress: true);
        } else if (alive()) {
          hideProgress();
        }
      },
      onAnnounce: (text) {
        if (identical(_adding, add)) announce(text);
      },
      onAdded: (ids) {
        if (alive()) added(ids);
      },
    );
    _adding = add;
    try {
      await run(add);
    } finally {
      _adding = null;
      busyChanged();
    }
  }

  Future<void> paste(Offset point) async {
    if (!external) {
      pasteHere(point);
      return;
    }
    await run((add) => add.runTransfer(() async {
      String? text;
      final images = await EmbedClipboard.system.readPaste(
        internal: controller.canPaste,
        images: acceptsImages,
        onText: (value) => text = value,
      );
      if (!alive() || add.cancelled) return [];
      if (text != null) pasteText(point, text!);
      if (images == null) pasteHere(point);
      return images ?? [];
    }), at: point);
  }

  Future<void> drop(Offset point, Future<List<ImageInput>> Function() read) async {
    Future<List<ImageInput>>? reading;
    unawaited(run((add) => add.runTransfer(() => reading = read()), at: point));
    await reading;
  }

  void pasteHere(Offset point) {
    if (!controller.canPaste) return;
    pastedHere.prepare();
    final before = imageCount();
    controller.paste(point.dx, point.dy);
    final pasted = imageCount() - before;
    if (pasted > 0) announce('Pasted $pasted ${pasted == 1 ? 'image' : 'images'}.');
    pastedHere.done();
  }

  void cancel() {
    final adding = _adding;
    _adding = null;
    adding?.cancel();
  }

  void _announceOnLinux(String text) {
    if (defaultTargetPlatform == TargetPlatform.linux) announce(text);
  }
}
