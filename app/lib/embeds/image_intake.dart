import 'dart:async';
import 'dart:ui' show Offset;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, VoidCallback, defaultTargetPlatform;
import 'package:flutter/services.dart' show PlatformException;

import '../canvas/app/canvas_controller.dart';
import 'add_images.dart';
import 'embed_clipboard.dart';

/// Images coming onto the canvas: picked files, a paste and a drop. One add runs at a time; its
/// progress shows in a toast that can cancel it, and screen readers hear what was added.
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
  });

  final CanvasController controller;

  /// How many images the canvas has now.
  final int Function() imageCount;

  /// The screen is still showing.
  final bool Function() alive;
  final void Function(String text) announce;
  final void Function(String message, {String? actionLabel, VoidCallback? onAction, bool progress,
      Duration? duration}) toast;

  /// Takes down the progress toast, when one shows.
  final void Function() hideProgress;

  /// Images [ids] were added: the screen selects them.
  final void Function(List<int> ids) added;

  /// A paste from Canvelis' own clipboard landed; [prepare] runs before it.
  final ({void Function() prepare, void Function() done}) pastedHere;

  /// The system clipboard and drops can carry images on this platform.
  bool external = false;

  AddImages? _adding;
  bool get busy => _adding != null;

  /// Picks PNG and JPEG files and adds them pinned at the center of the canvas area.
  Future<void> pick() async {
    const group = XTypeGroup(label: 'Images', extensions: ['png', 'jpg', 'jpeg']);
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
    }
  }

  /// Pastes at [point]: images from the system clipboard when it has some, else Canvelis' own.
  Future<void> paste(Offset point) async {
    if (!external) {
      pasteHere(point);
      return;
    }
    await run((add) => add.runTransfer(() async {
      final images = await EmbedClipboard.system.readPaste(internal: controller.canPaste);
      if (images == null && alive() && !add.cancelled) pasteHere(point);
      return images ?? [];
    }), at: point);
  }

  /// Adds the images of a drop at [point] and returns once they were read.
  Future<void> drop(Offset point, Future<List<ImageInput>> Function() read) async {
    Future<List<ImageInput>>? reading;
    unawaited(run((add) => add.runTransfer(() => reading = read()), at: point));
    await reading;
  }

  /// Pastes Canvelis' own clipboard at [point].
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
