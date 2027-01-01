import 'dart:async';
import 'dart:developer' show log;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../app/web_address.dart';
import 'web_helper.dart';
import 'web_page.dart';

typedef _Frame = ({int owner, String path, int width, int height});

class HelperPage extends WebPage {
  HelperPage(super.address, {WebHelper? helper}) : _helper = helper ?? WebHelper.shared;

  final WebHelper _helper;
  Future<void> get stopped => _helper.idle;
  ValueChanged<HelperPage>? onPopup;
  VoidCallback? onClose;

  int? _id;
  _Frame? _pending;
  bool _decoding = false;
  int _generation = 0;
  VoidCallback? _reading;
  ({int width, int height, double scale})? _size;
  bool _visible = true;
  String _selected = '';
  int _pressNumber = 0;
  int? _menuPress;

  final picture = ValueNotifier<ui.Image?>(null);
  final cursor = ValueNotifier<MouseCursor>(SystemMouseCursors.basic);

  static const _cursors = <String, MouseCursor>{
    'click': SystemMouseCursors.click,
    'text': SystemMouseCursors.text,
    'wait': SystemMouseCursors.wait,
    'progress': SystemMouseCursors.progress,
    'precise': SystemMouseCursors.precise,
    'help': SystemMouseCursors.help,
    'move': SystemMouseCursors.move,
    'grab': SystemMouseCursors.grab,
    'grabbing': SystemMouseCursors.grabbing,
    'forbidden': SystemMouseCursors.forbidden,
    'none': SystemMouseCursors.none,
    'resizeLeftRight': SystemMouseCursors.resizeLeftRight,
    'resizeUpDown': SystemMouseCursors.resizeUpDown,
  };

  void resize(int width, int height, double scale) {
    final size = (width: width, height: height, scale: scale);
    if (size == _size) return;
    _size = size;
    if (_id == null) {
      if (trouble == null) _open();
    } else {
      tell('size', {'width': width, 'height': height, 'scale': scale});
    }
  }

  void _open() {
    final (:width, :height, :scale) = _size!;
    _id = _helper.open(_hear, {
      'url': address,
      if (onSelectionAction != null && onPopup == null && !_helper.visual) 'selectionAction': true,
      if (onPopup != null) 'signIn': true,
      'referer': ?webReferer(address),
      'width': width,
      'height': height,
      'scale': scale,
    });
    if (!_visible) tell('hide', {'on': true});
  }

  void tell(String what, [Map<String, Object?> values = const {}]) {
    final id = _id;
    if (id == null) return;
    if (onSelectionAction != null) {
      if (what == 'press' && values['up'] == false) {
        _menuPress = null;
        if (values['button'] == 1 && values['menuGesture'] == true && _visible && !loading && trouble == null && !_helper.visual &&
            onPopup == null && onClose == null) {
          _pressNumber = _pressNumber % 0x7fffffff + 1;
          _menuPress = _pressNumber;
          values = {...values, 'selectionPress': _pressNumber};
        }
      } else if (_menuPress != null && (what == 'go' || what == 'back' || what == 'forward' || what == 'reload' ||
          what == 'size' || what == 'hide' || what == 'rest' || what == 'key' || what == 'wheel' ||
          what == 'touch' || what == 'focus' && values['on'] == false)) {
        _menuPress = null;
      }
    }
    _helper.tell(id, what, values);
  }

  void _hear(WebEvent event) {
    if (disposed) return;
    if (_helper.visual) onVisualEvent(event);
    if (_menuPress != null && (switch (event['event']) {
      'started' || 'failed' || 'address' || 'closed' || 'crashed' || 'broken' || 'selection' => true,
      'state' => event['loading'] == true,
      _ => false,
    })) {
      _menuPress = null;
    }
    switch (event) {
      case {'event': 'frame', 'memory': final String memory, 'width': final int width, 'height': final int height}:
        if (_id case final owner?) {
          _releasePending();
          _pending = (owner: owner, path: _helper.visual ? memory : '/dev/shm$memory', width: width, height: height);
          if (!_decoding) unawaited(_show());
        }
      case {'event': 'state', 'loading': final bool loading, 'back': final bool back, 'forward': final bool forward}:
        follow(loading: loading, canGoBack: back, canGoForward: forward);
      case {'event': 'started'}:
        started();
      case {'event': 'failed'}:
        fail(WebTrouble.unreachable);
      case {'event': 'popup', 'child': final int id}:
        final child = HelperPage('about:blank', helper: _helper).._id = id;
        _helper.attach(id, child._hear);
        onPopup!(child);
      case {'event': 'closed'}:
        if (onPopup != null) crash();
        onClose?.call();
      case {'event': 'crashed'}:
        crash();
      case {'event': 'broken', 'trouble': final WebTrouble trouble}:
        _resetFrames();
        _id = null;
        fail(trouble);
      case {'event': 'address', 'url': final String url}:
        follow(address: url);
      case {'event': 'cursor', 'name': final String name}:
        cursor.value = _cursors[name] ?? SystemMouseCursors.basic;
      case {'event': 'selectionAction', 'press': final int press}:
        if (press != _menuPress) return;
        _menuPress = null;
        if (_visible && !loading && trouble == null && !_helper.visual && onPopup == null && onClose == null) {
          onSelectionAction?.call();
        }
      case {'event': 'selection', 'text': final String text}:
        _selected = text;
      case {'event': 'copied', 'text': final String text}:
        unawaited(Clipboard.setData(ClipboardData(text: text)));
      case {'event': 'microphone', 'on': final bool on}:
        follow(microphoneOn: on);
      case {'event': 'ask'}:
        ask((allowed) => tell('answer', {'allow': allowed}));
    }
  }

  @protected
  void onVisualEvent(WebEvent event) {}

  void crash() {
    _resetFrames();
    if (_helper.visual || onPopup != null || onClose != null) {
      if (_id case final id?) _helper.close(id);
      _id = null;
    }
    fail(WebTrouble.crashed);
  }

  void _releasePending() {
    if (_pending case final frame?) {
      _pending = null;
      _helper.tell(frame.owner, 'taken');
    }
  }

  void _resetFrames() {
    _generation++;
    _releasePending();
    _reading?.call();
  }

  Future<void> _show() async {
    _decoding = true;
    while (_pending != null) {
      final frame = _pending!;
      _pending = null;
      final generation = _generation;
      void taken() {
        if (_reading == null) return;
        _reading = null;
        _helper.tell(frame.owner, 'taken');
      }
      _reading = taken;
      try {
        final image = await decodeFrame(frame.path, frame.width, frame.height, taken);
        if (disposed || generation != _generation) {
          image.dispose();
          continue;
        }
        final old = picture.value;
        picture.value = image;
        old?.dispose();
      } catch (error, stack) {
        log('Showing a web page failed', error: error, stackTrace: stack);
      } finally {
        taken();
      }
    }
    _decoding = false;
  }

  @protected
  Future<ui.Image> decodeFrame(String path, int width, int height, VoidCallback taken) async {
    ui.ImmutableBuffer? pixels;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      pixels = await ui.ImmutableBuffer.fromFilePath(path);
      taken();
      descriptor = ui.ImageDescriptor.raw(pixels, width: width, height: height, pixelFormat: ui.PixelFormat.bgra8888);
      codec = await descriptor.instantiateCodec();
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      pixels?.dispose();
    }
  }

  Future<void> copy({bool cut = false}) async {
    if (_selected.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _selected));
    if (cut) tell('cut');
  }

  Future<bool> paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text == null || text.isEmpty) return false;
    tell('insert', {'text': text});
    return true;
  }

  @override
  void go(String address) {
    requested(address);
    if (_id == null) {
      started();
      _open();
    } else {
      tell('go', {
        'url': address,
        'referer': ?webReferer(address),
      });
    }
  }

  @override
  void back() => tell('back');

  @override
  void forward() => tell('forward');

  @override
  void reload() => _id == null || trouble == WebTrouble.unreachable || webReferer(address) != null ? go(address) : tell('reload');

  @override
  void stop() => tell('stop');

  @override
  void show(bool visible) {
    if (visible == _visible) return;
    _visible = visible;
    tell('hide', {'on': !visible});
  }

  @override
  void rest() {
    show(false);
    tell('rest', {'on': true, 'script': quietMedia});
  }

  @override
  void wake() {
    tell('rest', {'on': false});
    show(true);
  }

  @override
  bool mayListen({required bool allowed}) => microphoneOn;

  @override
  void dispose() {
    _resetFrames();
    if (_id case final id?) _helper.close(id);
    super.dispose();
    picture.value?.dispose();
    picture.dispose();
    cursor.dispose();
  }
}
