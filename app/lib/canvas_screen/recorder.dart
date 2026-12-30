import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/render/frame_owner.dart';
import '../canvas/render/ink_replay.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas_folder.dart';
import '../embeds/recorder_box.dart';
import '../library_paths.dart';
import '../screens/canvas_layout.dart';
import '../src/rust/api.dart' show AudioMode, AudioState, EmbedFrame, FrameOut;
import '../theme/brand.dart';
import 'canvas_host.dart';

class CanvasRecorder {
  CanvasRecorder(this.host, this.canvasPath) {
    _interruptOwner = this;
    _interrupt.setMethodCallHandler((_) => stop());
  }

  static CanvasRecorder? _interruptOwner;
  static const _interrupt = MethodChannel('canvelis/recorder');
  static const _microphone = OptionalMethodChannel('canvelis/microphone');
  bool _hasFocus = false;
  bool _requesting = false;

  Future<bool> _permission() async {
    _requesting = true;
    try {
      final granted = await _microphone.invokeMethod<bool>('request');
      return granted ?? (Platform.isLinux || Platform.isWindows);
    } on PlatformException {
      return false;
    } finally {
      _requesting = false;
    }
  }

  Future<bool> _focus() async {
    if (!Platform.isAndroid || _hasFocus) return true;
    try {
      _hasFocus = await _interrupt.invokeMethod<bool>('acquire') == true;
      return _hasFocus;
    } on PlatformException {
      return false;
    }
  }

  void _release() {
    if (!_hasFocus) return;
    _hasFocus = false;
    unawaited(_interrupt.invokeMethod<void>('release'));
  }

  void background({required bool inactive}) {
    if (!(Platform.isAndroid || Platform.isIOS) || (inactive && _requesting)) return;
    unawaited(stop());
  }

  final CanvasHost host;
  final String? Function() canvasPath;
  final _checked = <BigInt>{};
  final _missing = <BigInt>{};
  final _ink = InkReplay();
  (int, BigInt, BigInt)? _cue;
  AudioState? _state;
  BigInt? _seekTarget;
  Timer? _capture;
  BigInt? _active;
  String? _file;
  Future<void>? _stopping;
  int _epoch = 0;
  bool _closed = false;
  bool _busy = false;
  bool _visible = false;

  String? get _folder {
    final root = host.settings.canvasFolder ?? (canvasPath() == null ? null : LibraryPaths.rawParent(canvasPath()!));
    return root == null ? null : CanvasFolder.soundFolder(root);
  }

  bool get _alive => !_closed && host.mounted();
  bool get recording => _state?.mode == AudioMode.recording;
  (int, BigInt)? _replacing;

  void _refresh() => host.frames.changed(FrameReason.tools);

  void recordLaser(int phase, Offset at) {
    if (recording && _active != null && _stopping == null && !_closed) {
      host.engine.recordLaser(phase, at.dx, at.dy);
    }
  }

  Widget? laserLayer(FrameOut frame, Widget? Function(List<(int, BigInt, double, double)>, BigInt) paint) {
    final replay = host.engine.replay;
    final at = _cue?.$3 ?? _state?.samples;
    if (frame.replay == null || replay == null || at == null || _stopping != null) return null;
    return paint(host.engine.laserReplay(replay.$2, at), at);
  }

  void prepare() {
    final state = _state;
    final key = _active;
    final cue = _cue;
    host.engine.replay = state != null && key != null && !recording ? (state.id, key)
        : cue == null ? null : (cue.$1, cue.$2);
  }

  Widget? layer(FrameOut? visible, FrameOut frame, Color accent) => _ink.layer(
    visible, frame, _cue?.$3 ?? _state?.samples, accent, host.settings.highlighterOverlap, host.engine.replayStrokes,
    take: host.engine.replay?.$2, paintCard: host.pictures?.paintReplayCard,
    paintActive: host.pictures?.paintReplayActive, repaint: host.pictures?.embeds,
  );

  void add() {
    host.closePopovers();
    if (host.engine.addRecorder() == null) {
      host.toasts.show('Couldn’t add a recorder.');
      return;
    }
    host.controller.edited();
    host.frames.changed(FrameReason.image);
  }

  Future<bool> _confirm(String title, String text, String action) async => await showDialog<bool>(
    context: host.context(),
    builder: (context) => AlertDialog(
      title: Text(title, style: Theme.of(context).textTheme.titleLarge),
      content: Text(text),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
      ],
    ),
  ) ?? false;

  bool _blocked() {
    if (!recording && !_busy && _stopping == null) return false;
    host.toasts.show('Another recording is running');
    return true;
  }

  Future<void> _import(EmbedFrame embed) async {
    if (_blocked()) return;
    final folder = _folder;
    if (folder == null) {
      host.toasts.show('Choose a canvas folder first.');
      return;
    }
    _busy = true;
    File? pending;
    String? failure;
    try {
      const type = XTypeGroup(label: 'Canvelis recording', extensions: ['opus'],
          mimeTypes: ['audio/opus', 'audio/ogg'], uniformTypeIdentifiers: ['public.audio']);
      final source = await openFile(acceptedTypeGroups: [type]);
      if (source == null || !_alive || _folder != folder) return;
      final (key, name) = host.engine.newSoundName();
      await Directory(folder).create(recursive: true);
      final file = File(LibraryPaths.context.join(folder, name));
      await file.create(exclusive: true);
      pending = file;
      await source.saveTo(file.path);
      final samples = await host.engine.soundSamples(file.path);
      if (samples == BigInt.zero) throw const FormatException();
      if (!_alive || _folder != folder || host.engine.soundName(embed.id) != null) return;
      if (!host.engine.attachSound(embed.id, key, samples)) {
        failure = 'Couldn’t attach the recording.';
        return;
      }
      pending = null;
      _checked.add(key);
      host.controller.edited();
      host.frames.changed(FrameReason.image);
    } on FileSystemException {
      failure = 'Couldn’t copy the recording.';
    } catch (_) {
      failure = 'Choose a Canvelis recording (.opus).';
    } finally {
      if (pending != null) {
        try {
          if (await pending.exists()) await pending.delete();
        } on FileSystemException {
          failure = 'Couldn’t remove the incomplete copy.';
        }
      }
      _busy = false;
      if (_alive && failure != null) host.toasts.show(failure);
    }
  }

  Future<void> record(EmbedFrame embed) async {
    if (_blocked()) return;
    final folder = _folder;
    if (folder == null) {
      host.toasts.show('Choose a canvas folder first.');
      return;
    }
    final key = embed.sound!.$1;
    if (key != BigInt.zero && _replacing != (embed.id, key)) {
      _replacing = (embed.id, key);
      if (_state?.id == embed.id || _cue?.$1 == embed.id) await stop();
      if (_alive) _refresh();
      return;
    }
    _replacing = null;
    final epoch = _epoch;
    _busy = true;
    try {
      final ask = await host.engine.pressRecord(embed.id);
      if (!_alive || epoch != _epoch) {
        if (ask.error == null && ask.mode == AudioMode.asking) await host.engine.stopAudioRequest(ask.request);
        return;
      }
      _cue = null;
      _release();
      _seekTarget = null;
      _state = ask.error == null ? ask : null;
      _active = null;
      _refresh();
      if (ask.error case final message?) {
        host.toasts.show(message);
        return;
      }
      final allowed = host.settings.microphoneAllowed || await _confirm('Use the microphone?',
          'Sound is kept on this computer beside your canvases. Recording starts when you allow access.', 'Allow');
      if (!_alive || epoch != _epoch) return;
      if (allowed && !host.settings.microphoneAllowed) {
        unawaited(host.keep(host.settings.copyWith(microphoneAllowed: true)));
      }
      final granted = allowed && await _permission();
      if (!_alive || epoch != _epoch) return;
      if (granted && !await _focus()) {
        if (_alive) host.toasts.show('No microphone available');
        await stop();
        return;
      }
      if (!_alive || epoch != _epoch) {
        _release();
        return;
      }
      final (key, name) = host.engine.newSoundName();
      final start = await host.engine.answerRecord(ask.request, granted, folder, key);
      if (!_alive || epoch != _epoch) return;
      if (start.request != ask.request) {
        _state = null;
        _release();
        return;
      }
      _state = start;
      if (start.error case final message?) host.toasts.show(message);
      if (!recording) {
        _release();
        _state = null;
        return;
      }
      if (!host.engine.attachSound(embed.id, key, BigInt.zero)) {
        await stop();
        return;
      }
      _capture = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (_alive && _stopping == null) _poll();
      });
      _active = key;
      _file = name;
      _checked.add(key);
      host.controller.edited();
      host.frames.changed(FrameReason.image);
      await host.controller.flush();
    } finally {
      _busy = false;
      if (_alive) _refresh();
    }
  }

  Future<void> _probe(BigInt key, BigInt length, String path) async {
    try {
      final samples = await host.engine.soundSamples(path);
      if (!_alive || key == _active || (length == samples && length != BigInt.zero)) return;
      if (host.engine.finishSound(key, samples)) {
        host.controller.edited();
        host.frames.changed(FrameReason.image);
      }
    } catch (_) {
      if (_alive) {
        _missing.add(key);
        _refresh();
      }
    }
  }

  void follow(FrameOut frame, Size viewport) {
    if (_replacing case (final id, final key)) {
      if (!frame.pinned.any((e) => e.id == id && e.sound?.$1 == key)) _replacing = null;
    }
    final previous = _state;
    if (_cue != null && frame.replay == null) _cue = null;
    if (previous != null && _active != null && _stopping == null) {
      final current = frame.pinned.where((e) => e.id == previous.id).firstOrNull;
      if (current == null ? host.engine.soundName(previous.id) != _file : current.sound?.$1 != _active) {
        unawaited(stop());
      } else if (previous.mode == AudioMode.playing) {
        _poll();
      }
    }
    _visible = false;
    for (final embed in frame.pinned) {
      final key = embed.sound?.$1;
      if (key == null || key == BigInt.zero) continue;
      if (_state?.id == embed.id) {
        final rect = embed.pictureRect;
        _visible = rect.width >= 145 && (Offset.zero & viewport).contains(rect.topLeft + Offset(rect.width * .1, rect.height / 2));
      }
      if (!_checked.add(key)) continue;
      final name = host.engine.soundName(embed.id);
      final folder = _folder;
      if (folder == null || name == null) {
        _missing.add(key);
      } else {
        unawaited(_probe(key, embed.sound!.$2, LibraryPaths.context.join(folder, name)));
      }
    }
  }

  void _poll() {
    final owner = _state?.request;
    if (owner == null) return;
    final next = host.engine.audioState();
    if (next.request != owner || next.mode == AudioMode.idle) {
      unawaited(_finish(owner, next));
    } else {
      _state = next;
      _refresh();
    }
  }

  Future<void> _finish(BigInt owner, AudioState last) async {
    if (_state?.request != owner) return;
    _release();
    _capture?.cancel();
    _capture = null;
    final key = _active;
    final save = recording && key != null;
    _seekTarget = null;
    _state = null;
    _active = null;
    _file = null;
    if (!_alive) return;
    _refresh();
    if (last.request != owner) return;
    if (last.error case final message?) host.toasts.show(message);
    if (save && host.engine.finishSound(key, last.samples)) {
      host.controller.edited();
      host.frames.changed(FrameReason.image);
      await host.controller.flush();
    }
  }

  Future<void> stop() {
    _epoch++;
    _seekTarget = null;
    if (_cue != null && _alive) _refresh();
    _cue = null;
    if (_stopping case final stopping?) return stopping;
    final state = _state;
    if (state == null) return Future.value();
    return _stopping = host.engine.stopAudioRequest(state.request)
        .then((last) => _finish(state.request, last)).whenComplete(() => _stopping = null);
  }

  Future<void> _main(EmbedFrame embed) async {
    final key = embed.sound!.$1;
    if (recording && embed.id == _state?.id) return stop();
    if (_blocked()) return;
    final path = _folder;
    final name = host.engine.soundName(embed.id);
    if (path == null || name == null) return;
    final epoch = _epoch;
    final same = _state?.id == embed.id && key == _active;
    final pause = same && _state?.mode == AudioMode.playing ? _state!.request : null;
    final at = same ? (_seekTarget ?? _state!.samples)
        : _cue?.$1 == embed.id && _cue?.$2 == key ? _cue!.$3 : BigInt.zero;
    _cue = null;
    _busy = true;
    try {
      if (pause == null && !await _focus()) {
        if (_alive) host.toasts.show('Couldn’t play this recording');
        return;
      }
      if (!_alive || epoch != _epoch) {
        _release();
        return;
      }
      if (pause == null) _seekTarget = null;
      final result = pause != null ? await host.engine.pauseAudio(pause) :
          await host.engine.playAudio(embed.id, LibraryPaths.context.join(path, name), at);
      if (!_alive || epoch != _epoch) {
        if (pause == null && result.error == null && result.mode == AudioMode.playing) {
          await host.engine.stopAudioRequest(result.request);
        }
        _release();
        return;
      }
      if (pause != null) {
        if (_state?.request != pause) return;
        if (result.request != pause) return _finish(pause, result);
        if (result.mode == AudioMode.paused) {
          _release();
          _poll();
          return;
        }
      }
      if (result.mode != AudioMode.playing) _release();
      if (result.error case final message?) {
        host.toasts.show(message);
        if (message == 'Sound file missing') _missing.add(key);
      }
      _state = result.mode == AudioMode.playing || result.mode == AudioMode.paused ? result : null;
      _active = _state == null ? null : key;
      _file = name;
      _refresh();
    } finally {
      _busy = false;
    }
  }

  Future<void> _seek(EmbedFrame embed, BigInt at) async {
    if (!recording && at >= embed.sound!.$2) {
      await stop();
      if (_alive) _refresh();
      return;
    }
    if (_state?.id == embed.id && !recording && _active != null && _active == embed.sound!.$1) {
      final epoch = _epoch;
      if (_busy || _stopping != null) return;
      final owner = _state!.request;
      final pending = _seekTarget != null;
      _seekTarget = at;
      if (pending) return;
      try {
        while (true) {
          final target = _seekTarget!;
          final next = await host.engine.seekAudio(target, owner: owner);
          if (!_alive || epoch != _epoch || _state?.request != owner || _seekTarget == null) return;
          if (next.request != owner || next.mode == AudioMode.idle) return _finish(owner, next);
          if (next.id != embed.id || _active != embed.sound!.$1) return;
          if (target != _seekTarget) continue;
          if (_state?.mode == AudioMode.paused || next.mode == AudioMode.paused) {
            _poll();
            return;
          }
          _state = next;
          break;
        }
      } finally {
        if (epoch == _epoch && _state?.request == owner) _seekTarget = null;
      }
    } else {
      if (recording || _busy) return;
      if (_active != null) await stop();
      if (!_alive) return;
      _cue = (embed.id, embed.sound!.$1, at);
    }
    _refresh();
  }

  Widget box(EmbedFrame embed) {
    final (key, length) = embed.sound!;
    final state = _state?.id == embed.id && key == _active ? _state : null;
    final at = _cue?.$1 == embed.id && _cue?.$2 == key ? _cue?.$3 : null;
    return RecorderBox(
      key: ValueKey('recorder-${embed.id}'), id: embed.id,
      onKeep: _replacing == (embed.id, key) ? () {
        _replacing = null;
        _refresh();
      } : null,
      onImport: () => unawaited(_import(embed)),
      mode: state?.mode ?? (at == null ? AudioMode.idle : AudioMode.paused),
      samples: state?.samples ?? at ?? BigInt.zero, length: length, missing: _missing.contains(key),
      onRecord: () => unawaited(record(embed)), onMain: () => unawaited(_main(embed)),
      onSeek: (at) => unawaited(_seek(embed, at)),
    );
  }

  Widget? indicator(CanvasChromeLayout layout, {required bool covered}) {
    if (!recording || (_visible && !covered)) return null;
    final tokens = BrandTokens.of(host.context());
    return Positioned(top: layout.clearTop + 6, left: 0, right: 0, child: Center(
      child: FilledButton.icon(
        key: const ValueKey('recorder-stop-away'),
        style: FilledButton.styleFrom(backgroundColor: tokens.danger, foregroundColor: tokens.onDanger, minimumSize: const Size(0, 48)),
        onPressed: stop, icon: const Icon(Icons.stop_rounded), label: const Text('Recording · Stop'),
      ),
    ));
  }

  void dispose() {
    _closed = true;
    host.engine.clearReplay();
    _ink.dispose();
    _capture?.cancel();
    if (identical(_interruptOwner, this)) {
      _interruptOwner = null;
      _interrupt.setMethodCallHandler(null);
    }
    unawaited(stop());
  }
}
