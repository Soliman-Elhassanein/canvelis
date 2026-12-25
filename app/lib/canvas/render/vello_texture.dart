import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show FlutterError, FlutterErrorDetails, ValueNotifier, kIsWeb, listEquals, visibleForTesting;
import 'package:flutter/rendering.dart' show PaintingContext, RenderProxyBox, TextureLayer;
import 'package:flutter/services.dart' show MethodCall, MethodChannel, MissingPluginException, PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' as frb show PlatformInt64Util, Uint64List;

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' show VisibleTile;
import 'frame_owner.dart';
import 'vello_tiles.dart';

export 'vello_tiles.dart' show VelloPresentationPath;

enum DirectMode {
  off,

  on,

  force;

  static DirectMode fromDefine(String value) => switch (value) {
    'on' => DirectMode.on,
    'force' => DirectMode.force,
    _ => DirectMode.off,
  };
}

abstract interface class InkTextureTransport {
  Future<List<int>> open(VelloDirectTarget target);

  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height});

  Future<void> dropUnused(int target, int slot, int generation);

  Future<void> close(int target);

  Future<Map<String, Object?>> stats(int target);

  set onFailed(void Function(int target, String reason)? callback);
}

class DirectUnavailable implements Exception {
  const DirectUnavailable(this.reason);

  final String reason;

  @override
  String toString() => 'Direct Vello presentation unavailable: $reason';
}

class _TargetUnavailable extends DirectUnavailable {
  const _TargetUnavailable(super.reason);
}

class ChannelInkTransport implements InkTextureTransport {
  ChannelInkTransport([this._channel = const MethodChannel('canvelis/vello_texture')]) {
    _channel.setMethodCallHandler(_handle);
  }

  static final shared = ChannelInkTransport();

  final MethodChannel _channel;
  final _failures = <int, void Function(int, String)>{};
  void Function(int target, String reason)? _onFailed;

  final collectorTextureId = ValueNotifier<int?>(null);
  int _collectorSeq = 0;
  int _collectedSeq = 0;

  @override
  set onFailed(void Function(int target, String reason)? callback) => _onFailed = callback;

  Future<Object?> _handle(MethodCall call) async {
    if (call.method == 'collected') {
      if (call.arguments case {'pending': final int pending, 'seq': final int seq}) {
        if (seq > _collectedSeq) _collectedSeq = seq;
        if (pending == 0 && _collectedSeq >= _collectorSeq) {
          collectorTextureId.value = null;
        } else {
          WidgetsBinding.instance.scheduleFrame();
        }
      }
      return null;
    }
    if (call.method != 'failed') return null;
    if (call.arguments case {'target': final int target, 'reason': final String reason}) {
      _failures[target]?.call(target, reason);
    }
    return null;
  }

  @override
  Future<List<int>> open(VelloDirectTarget target) async {
    final callback = _onFailed;
    _onFailed = null;
    final targetId = target.id.toInt();
    try {
      final ids = await _channel.invokeListMethod<int>('open', {
        'target': targetId,
        'slots': target.slots,
        'entry': target.entry.toInt(),
        'deviceUuid': Uint8List.fromList(target.deviceUuid),
        'driverUuid': Uint8List.fromList(target.driverUuid),
      });
      if (ids == null || ids.length != target.slots) throw const DirectUnavailable('no textures');
      if (callback != null) _failures[targetId] = callback;
      return ids;
    } on PlatformException catch (e) {
      throw DirectUnavailable(e.message ?? e.code);
    } on MissingPluginException catch (e) {
      throw DirectUnavailable(e.message ?? 'no texture plugin');
    }
  }

  @override
  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height}) async {
    try {
      await _channel.invokeMethod<void>('present', {
        'target': target,
        'slot': slot,
        'generation': generation,
        'width': ?width,
        'height': ?height,
        'retire': Int64List.fromList([for (final (s, g) in retire) ...[s, g]]),
        'drop': Int64List.fromList([for (final (s, g) in drop) ...[s, g]]),
      });
    } on PlatformException catch (e) {
      throw DirectUnavailable(e.message ?? e.code);
    } on MissingPluginException catch (e) {
      throw DirectUnavailable(e.message ?? 'no texture plugin');
    }
  }

  @override
  Future<void> dropUnused(int target, int slot, int generation) =>
      _channel.invokeMethod<void>('dropUnused', {'target': target, 'slot': slot, 'generation': generation});

  @override
  Future<void> close(int target) async {
    _failures.remove(target);
    final reply = await _channel.invokeMethod<Object?>('close', {'target': target});
    if (reply case {'collector': final int collector, 'seq': final int seq} when collector > 0) {
      if (seq > _collectorSeq) _collectorSeq = seq;
      if (_collectedSeq < _collectorSeq) collectorTextureId.value = collector;
    }
  }

  @override
  Future<Map<String, Object?>> stats(int target) async =>
      (await _channel.invokeMapMethod<String, Object?>('stats', {'target': target})) ?? const {};
}

abstract interface class DirectCore {
  Future<VelloDirectTarget> open();
  Future<VelloDirectFrame> render(int target, int generation, int width, int height,
      List<VelloInkTile> changed, List<BigInt> keep, List<VelloPlacement> placements);
  VelloDirectStatus discard(int target, int slot, int generation);
  Future<void> close(int target);
}

frb.Uint64List uint64ListFromBigInts(List<BigInt> values) {
  final out = frb.Uint64List(values.length);
  for (var i = 0; i < values.length; i++) {
    out[i] = values[i];
  }
  return out;
}

class RustDirectCore implements DirectCore {
  const RustDirectCore();

  @override
  Future<VelloDirectTarget> open() => velloDirectOpen();

  @override
  Future<VelloDirectFrame> render(int target, int generation, int width, int height,
          List<VelloInkTile> changed, List<BigInt> keep, List<VelloPlacement> placements) =>
      Future(() => velloDirectRender(
          target: frb.PlatformInt64Util.from(target),
          generation: frb.PlatformInt64Util.from(generation),
          width: width,
          height: height,
          changed: changed,
          keep: uint64ListFromBigInts(keep),
          placements: placements));

  @override
  VelloDirectStatus discard(int target, int slot, int generation) => velloDirectDiscard(
      target: frb.PlatformInt64Util.from(target),
      slot: slot,
      generation: frb.PlatformInt64Util.from(generation));

  @override
  Future<void> close(int target) => velloDirectClose(target: frb.PlatformInt64Util.from(target));
}

typedef _Glow = ({VisibleTile source, HighlighterOverlap overlap, bool darkPaper});

class _Ink {
  _Ink(this.tile, this.version, this.bounds, this.generation, this.glow)
      : extent = bounds == null ? 0.0 : bounds.topLeft.distance + bounds.bottomRight.distance;

  final VelloInkTile? tile;
  final int version;
  final ui.Rect? bounds;
  final BigInt? generation;
  final _Glow? glow;
  final double extent;

  bool reaches(ui.Rect area, _Placed at) {
    final (_, _, scale, _, dx, dy) = at;
    final near = ui.Rect.fromLTRB(
        (area.left - dx) / scale, (area.top - dy) / scale, (area.right - dx) / scale, (area.bottom - dy) / scale);
    if (!bounds!.overlaps(near)) return false;
    final VelloInkTile(:points, :counts) = tile!;
    var first = 0;
    for (final count in counts) {
      final end = first + count * 2;
      var left = double.infinity, top = double.infinity;
      var right = double.negativeInfinity, bottom = double.negativeInfinity;
      for (var i = first; i < end; i += 2) {
        left = math.min(left, points[i]);
        top = math.min(top, points[i + 1]);
        right = math.max(right, points[i]);
        bottom = math.max(bottom, points[i + 1]);
      }
      if (right > near.left && left < near.right && bottom > near.top && top < near.bottom) return true;
      first = end;
    }
    return false;
  }
}

typedef _Placed = (BigInt, int, double, double, double, double);

class _Key {
  _Key(this.width, this.height, this.placed,
      {this.inks = const [], this.resting = const [], this.pose, this.stretching, this.content = const [], this.fits = false, this.ratio = 1});

  final int width;
  final int height;
  final List<_Placed> placed;
  final List<_Ink> inks;
  final List<BigInt> resting;
  final InkPose? pose;
  final int? stretching;
  final List<(BigInt, int, double, double, double)> content;
  final bool fits;
  final double ratio;

  bool sameSize(_Key other) => width == other.width && height == other.height && ratio == other.ratio;

  bool same(_Key? other) =>
      other != null && width == other.width && height == other.height && listEquals(placed, other.placed);

  bool sameContent(_Key? other) => other != null && sameSize(other) && listEquals(content, other.content);

  bool samePicture(_Key? other) =>
      sameContent(other) || stretching != null && stretching == other?.stretching && sameSize(other!);
}

class _Shown {
  _Shown(this.slot, this.generation, this.key);

  final int slot;
  final int generation;
  final _Key key;
  bool used = false;
}

typedef _Motion = ({Matrix4 transform, ui.FilterQuality filter, ui.Rect? kept});

typedef _Screen = ({_Shown? main, Matrix4? transform, ui.FilterQuality filter, _Shown? float, int view});

class _Lane {
  _Lane({required this.floating});

  final bool floating;
  int? target;
  List<int> textures = const [];
  final sent = <BigInt, int>{};
  var generation = 0;
  _Key? wanted;
  _Shown? shown;
  _Shown? covering;
  final bound = <_Shown>[];
  bool busy = false;
  bool opening = false;
  int openEpoch = 0;
  Timer? retry;
  int busyReplies = 0;

  String? failure;
  int rendered = 0;
  int lateFrames = 0;

  void forget() {
    retry?.cancel();
    retry = null;
    shown = null;
    covering = null;
  }

  void reset() {
    forget();
    target = null;
    textures = const [];
    sent.clear();
    bound.clear();
    wanted = null;
    busyReplies = 0;
    failure = null;
  }
}

class VelloTexture {
  VelloTexture({
    required this._frames,
    this.mode = DirectMode.on,
    this._core = const RustDirectCore(),
    this._transport,
    this.recoveryDelay = const Duration(milliseconds: 250),
    this.pressureCooldown = const Duration(seconds: 5),
    this.floatingIdleDelay = const Duration(seconds: 2),
    this.motionSettleDelay = const Duration(milliseconds: 80),
    this.maxSideLimit,
    this.budgetBytesLimit,
  });

  static const maxRecoveries = 3;

  final Duration recoveryDelay;
  final Duration pressureCooldown;
  final Duration floatingIdleDelay;
  final Duration motionSettleDelay;
  final int? maxSideLimit;
  final int? budgetBytesLimit;

  int recoveries = 0;

  String? adapter;
  Timer? _recovery;
  Timer? _pressureTimer;
  Timer? _floatIdle;
  Timer? _mainSettle;
  _Key? _lastMotionWanted;
  Matrix4? _mainTransform;
  ui.FilterQuality _mainFilter = ui.FilterQuality.none;
  ui.Rect? _mainKept;

  String? lastMotionRejectReason;

  final Map<String, int> motionRejectReasons = {};
  bool _relieved = false;
  bool _permanentFailure = false;
  bool _retryPressureAfterOpen = false;
  bool _retryRecoveryAfterOpen = false;
  int _pressureStreak = 0;
  int _maxSide = 8192;
  int _budgetBytes = 256 << 20;
  int _slots = 3;
  double? _lastRatio;

  bool writing = false;

  int get _effectiveMaxSide => maxSideLimit == null ? _maxSide : math.min(_maxSide, maxSideLimit!);
  int get _effectiveBudgetBytes => budgetBytesLimit == null ? _budgetBytes : math.min(_budgetBytes, budgetBytesLimit!);
  int _laneBytes(int width, int height) => width * height * 4 * (_slots + 1);
  bool _floatFits((int, int) size) => _laneBytes(size.$1, size.$2) * 2 <= _effectiveBudgetBytes;

  final FrameOwner _frames;
  final DirectMode mode;
  final DirectCore _core;
  InkTextureTransport? _transport;
  final _main = _Lane(floating: false);
  final _float = _Lane(floating: true);
  final _pendingOpens = <Future<void>>[];
  final _pendingCloses = <Future<void>>[];
  Future<void>? _disposeFuture;

  static bool get _platformHasTransport =>
      !kIsWeb && (Platform.isLinux || Platform.isAndroid || Platform.isIOS || Platform.isMacOS || Platform.isWindows);

  bool get _canRecover => !_permanentFailure && recoveries < maxRecoveries;

  Future<void> open() async {
    if (_main.target != null || _main.opening || _closed || _relieved) return;
    try {
      if (mode == DirectMode.off) throw const DirectUnavailable('direct presentation is off');
      final transport = _transport ??= _platformHasTransport ? ChannelInkTransport.shared : null;
      if (transport == null) throw const DirectUnavailable('no transport for this platform');
      if (await _openLane(_main, transport)) _frames.changed(FrameReason.texture);
    } catch (error) {
      if (_closed || _relieved) return;
      final refusal = error is DirectUnavailable ? error : _TargetUnavailable('$error');
      failure = refusal.reason;
      if (refusal is _TargetUnavailable) {
        _scheduleRecovery();
      } else {
        _permanentFailure = true;
      }
      if (mode == DirectMode.force) throw refusal;
    }
  }

  void _scheduleRecovery() {
    if (_closed || _relieved || !_canRecover || _recovery != null) return;
    _recovery = Timer(recoveryDelay * (1 << recoveries), _recover);
  }

  Future<void> _recover() async {
    _recovery = null;
    final transport = _transport;
    if (_closed || _relieved || !_canRecover || transport == null || _main.target != null) return;
    if (_main.opening) {
      _retryRecoveryAfterOpen = true;
      return;
    }
    if (writing) {
      _recovery = Timer(recoveryDelay, _recover);
      return;
    }
    recoveries++;
    try {
      if (!await _openLane(_main, transport)) return;
      failure = null;
      _frames.changed(FrameReason.texture);
    } catch (error) {
      if (_closed || _relieved) return;
      final refusal = error is DirectUnavailable ? error : _TargetUnavailable('$error');
      failure = refusal.reason;
      _report(refusal, 'vello texture');
      if (refusal is _TargetUnavailable) {
        _scheduleRecovery();
      } else {
        _permanentFailure = true;
      }
      _frames.changed(FrameReason.texture);
    }
  }

  void relieve() {
    if (_closed) return;
    _relieved = true;
    _pressureStreak = (_pressureStreak + 1).clamp(1, 4);
    _recovery?.cancel();
    _recovery = null;
    _retryRecoveryAfterOpen = false;
    _retryPressureAfterOpen = false;
    _floatIdle?.cancel();
    _floatIdle = null;
    _pressureTimer?.cancel();
    _pressureTimer = null;
    _shut();
    if (!_permanentFailure && (failure == null || recoveries < maxRecoveries)) {
      _pressureTimer = Timer(pressureCooldown * (1 << (_pressureStreak - 1)), _recoverFromPressure);
    }
    _frames.changed(FrameReason.texture);
  }

  Future<void> _recoverFromPressure() async {
    _pressureTimer = null;
    final transport = _transport;
    if (_closed || !_relieved || _permanentFailure || transport == null || _main.target != null) return;
    final hadFailure = failure != null;
    if (hadFailure && recoveries >= maxRecoveries) {
      _relieved = false;
      return;
    }
    if (_main.opening) {
      _retryPressureAfterOpen = true;
      return;
    }
    if (writing) {
      _pressureTimer = Timer(recoveryDelay, _recoverFromPressure);
      return;
    }
    if (hadFailure) recoveries++;
    try {
      if (!await _openLane(_main, transport)) return;
      failure = null;
      _relieved = false;
      _frames.changed(FrameReason.texture);
    } catch (error) {
      if (_closed || !_relieved) return;
      _relieved = false;
      final refusal = error is DirectUnavailable ? error : _TargetUnavailable('$error');
      failure = refusal.reason;
      _report(refusal, 'vello texture');
      if (refusal is _TargetUnavailable) {
        _scheduleRecovery();
      } else {
        _permanentFailure = true;
      }
      _frames.changed(FrameReason.texture);
    }
  }

  Future<bool> _openLane(_Lane lane, InkTextureTransport transport) {
    final future = _openLaneWork(lane, transport);
    final settled = future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _pendingOpens.add(settled);
    settled.whenComplete(() => _pendingOpens.remove(settled));
    return future;
  }

  Future<bool> _openLaneWork(_Lane lane, InkTextureTransport transport) async {
    if (_closed) return false;
    lane.opening = true;
    final epoch = ++lane.openEpoch;
    bool stale() => _closed || lane.openEpoch != epoch || (lane.floating && !opened);
    VelloDirectTarget? target;
    try {
      target = await _core.open().catchError((Object e) {
        final message = '$e';
        throw _isPermanentCapabilityRefusal(message)
            ? DirectUnavailable(message)
            : _TargetUnavailable(message);
      });
      if (stale()) {
        final id = target.id.toInt();
        target = null;
        await _trackClose(_closeCore(id));
        return false;
      }
      transport.onFailed = (id, reason) {
        if (id == lane.target) lane.floating ? _failFloating(reason) : _fail(reason);
      };
      final textures = await transport.open(target);
      if (stale()) {
        final id = target.id.toInt();
        target = null;
        await _trackClose(_closeLane(transport, id));
        return false;
      }
      if (!lane.floating) {
        _slots = target.slots;
        _maxSide = target.maxSide;
        _budgetBytes = target.budgetBytes.toInt();
        adapter = target.adapter;
      }
      lane
        ..textures = textures
        ..target = target.id.toInt();
      return true;
    } catch (_) {
      if (target != null) {
        await _trackClose(_closeLane(transport, target.id.toInt()));
      }
      if (stale()) return false;
      rethrow;
    } finally {
      lane.opening = false;
      if (!lane.floating && !_closed) {
        if (_retryPressureAfterOpen) {
          _retryPressureAfterOpen = false;
          if (_relieved && _pressureTimer == null && _main.target == null) {
            scheduleMicrotask(_recoverFromPressure);
          }
        } else if (_retryRecoveryAfterOpen) {
          _retryRecoveryAfterOpen = false;
          if (!_relieved && _recovery == null && _main.target == null) {
            scheduleMicrotask(_recover);
          }
        }
      }
    }
  }

  void prepareFloating({double? ratio}) {
    final transport = _transport;
    if (!opened || _relieved || transport == null || _float.target != null || _float.opening || _float.failure != null) {
      return;
    }
    final checkRatio = ratio ?? _lastRatio;
    if (checkRatio != null) {
      final size = _size(checkRatio);
      if (size == null || !_floatFits(size)) return;
    }
    unawaited(_openLane(_float, transport).then((ok) {
      if (ok) _frames.changed(FrameReason.texture);
    }, onError: (Object error) {
      if (!_closed && opened && !_relieved) {
        _failFloating(error is DirectUnavailable ? error.reason : '$error');
      }
    }));
  }

  void _closeFloating() {
    _floatIdle?.cancel();
    _floatIdle = null;
    _float.openEpoch++;
    final transport = _transport;
    final target = _float.target;
    final failed = _float.failure;
    _float.reset();
    _float.failure = failed;
    if (transport != null && target != null && failed == null) {
      unawaited(_trackClose(_closeLane(transport, target)));
    }
  }

  @visibleForTesting
  int? get targetId => _main.target;

  bool get opened => _main.target != null && failure == null && !_closed;

  bool get _floatOpened => opened && _float.target != null && _float.failure == null;

  final _ink = <BigInt, _Ink>{};
  var _version = 0;
  bool _closed = false;

  bool orderAllows = false;

  ui.Size viewport = ui.Size.zero;

  String? failure;

  String? get floatingFailure => _float.failure;

  int get rendered => _main.rendered;
  int shownFrames = 0;
  int get lateFrames => _main.lateFrames;

  int get floatingRendered => _float.rendered;
  int floatingFrames = 0;
  int floatingPoses = 0;
  InkPose? _lastFloatingPose;

  _Screen? _screen;
  bool _grabHeld = false;
  bool _grabWaits = false;
  bool _dropHeld = false;
  bool _regrabbed = false;
  bool _held = false;
  InkPose? _draggedPose;
  _Key? _merging;

  bool get covering => _main.covering != null || (_dropHeld && _float.covering != null);

  ui.Rect? get kept => _main.covering == null ? null : _mainKept;

  bool get exactCovering => _main.covering != null && _mainTransform == null && !coversFloating;

  bool get coversFloating => _float.covering != null || (_grabHeld && _main.covering != null);

  bool get holdsScreen => _held;

  bool get showsFloating => _float.covering != null;

  InkPose? get draggedPose => _draggedPose;

  bool get floatingExact => _float.covering != null && _floatTransform == null;

  bool hasRetainedInk(BigInt id) => _ink[id]?.tile != null;

  bool get eligible => opened && (_main.wanted != null || coversFloating);

  int get coveredTiles => _main.covering?.key.placed.length ?? 0;

  @visibleForTesting
  int get debugInkCount => _ink.length;

  @visibleForTesting
  int get debugSentCount => _main.sent.length;

  static bool keepsOrder(FrameOut frame, {bool liveAbove = false}) {
    if (frame.spaceKind != SpaceKind.infinite) return false;
    final live = frame.activeTransform != null &&
        (frame.activeMesh.indices.isNotEmpty || frame.activeMesh.outlineCounts.isNotEmpty);
    if (frame.selection case final selection?) {
      if (!liveAbove || (live && selection.pivot.isNotEmpty)) return false;
    }
    return !live || liveAbove;
  }

  bool _glowFits(_Glow? glow, VelloStyle style) =>
      glow == null || (glow.overlap == style.overlap && glow.darkPaper == style.darkPaper.contains(glow.source.id));

  _Ink? _onScreen(BigInt id, BigInt? generation, VelloStyle style) {
    final shown = _main.shown?.key;
    if (shown == null || generation == null) return null;
    final at = shown.placed.indexWhere((placed) => placed.$1 == id);
    if (at < 0) return null;
    final ink = shown.inks[at];
    return ink.generation == generation && _glowFits(ink.glow, style) ? ink : null;
  }

  _Ink _built(VisibleTile content, VelloStyle style, BigInt? generation) {
    if (_onScreen(content.id, generation, style) case final ink?) return ink;
    final darkPaper = style.darkPaper.contains(content.id);
    final built = _inkTile(content, style.overlap, darkPaper);
    final glows = content.changedStyles?.any((run) => run.isHighlighter) ?? false;
    return _Ink(built?.$1, ++_version, built?.$2, generation,
        glows ? (source: content, overlap: style.overlap, darkPaper: darkPaper) : null);
  }

  void update(List<VisibleTile> visible, double ratio,
      {VelloFloating? floating, InkPose? rested, int? view, VelloStyle style = const VelloStyle()}) {
    if (_closed) return;
    _lastRatio = ratio;
    final pieces = floating?.pieces ?? const <VisibleTile>[];
    var anyChanged = false;
    var allKnown = pieces.isEmpty && _ink.length == visible.length;
    for (final tile in visible) {
      if (tile.changedMesh != null) {
        anyChanged = true;
        _ink[tile.id] = _built(tile, style, tile.contentGeneration);
      } else if (tile.clonedFrom case final srcId?
          when tile.contentGeneration == null || _ink[tile.id]?.generation != tile.contentGeneration) {
        final src = _ink[srcId];
        if (src != null) {
          anyChanged = true;
          final srcTile = src.tile;
          _ink[tile.id] = _Ink(
            srcTile == null
                ? null
                : VelloInkTile(id: tile.id, points: srcTile.points, counts: srcTile.counts, runs: srcTile.runs),
            ++_version,
            src.bounds,
            tile.contentGeneration,
            src.glow,
          );
        } else {
          allKnown = false;
        }
      } else if (_ink[tile.id] case final ink?) {
        if (!_glowFits(ink.glow, style)) {
          anyChanged = true;
          _ink[tile.id] = _built(ink.glow!.source, style, ink.generation);
        }
      } else {
        allKnown = false;
      }
    }
    for (final tile in pieces) {
      if (tile.changedMesh != null) {
        anyChanged = true;
        _ink[tile.id] = _built(tile, style, tile.contentGeneration);
      }
    }
    if (anyChanged || !allKnown) {
      final seen = <BigInt>{
        for (final tile in visible) tile.id,
        for (final tile in pieces) tile.id,
      };
      _ink.removeWhere((id, _) => !seen.contains(id));
    }
    final drawable = pieces.every((piece) => _ink[piece.id]?.tile != null);
    final main = _main..covering = null;
    _mainTransform = null;
    _mainFilter = ui.FilterQuality.none;
    _mainKept = null;
    main.wanted = drawable ? _keyFor(visible, ratio, resting: [for (final piece in pieces) piece.id]) : null;
    if (main.wanted == null) main.busyReplies = 0;
    _float.covering = null;
    _draggedPose = null;
    _held = _holdScreen(visible, ratio, floating, rested, view);
    if (_held) return;
    final shown = main.shown;
    if (shown != null && shown.key.same(main.wanted)) {
      _mainSettle?.cancel();
      _mainSettle = null;
      _lastMotionWanted = null;
      main.covering = shown..used = true;
      shownFrames++;
    } else if (main.wanted != null) {
      final motion = _motionPlacement(shown, main.wanted!, ratio);
      if (motion != null) {
        main.covering = shown!..used = true;
        _mainTransform = motion.transform;
        _mainFilter = motion.filter;
        _mainKept = motion.kept;
        shownFrames++;
        final moved = _lastMotionWanted == null || !main.wanted!.same(_lastMotionWanted);
        _lastMotionWanted = main.wanted;
        if (motion.kept != null) {
          _mainSettle?.cancel();
          _mainSettle = null;
          _pump(main);
        } else if (moved || (_mainSettle == null && !main.busy)) {
          _mainSettle?.cancel();
          _mainSettle = Timer(motionSettleDelay, () {
            _mainSettle = null;
            if (!_closed) _pump(_main);
          });
        }
      } else {
        _mainSettle?.cancel();
        _mainSettle = null;
        _lastMotionWanted = null;
        _pump(main);
      }
    } else {
      _mainSettle?.cancel();
      _mainSettle = null;
      _lastMotionWanted = null;
    }
    _updateFloating(floating != null && pieces.isNotEmpty && drawable ? floating : null, ratio,
        committedShown: main.covering != null || visible.isEmpty);
    _rememberScreen(floating, view);
  }

  bool _holdScreen(List<VisibleTile> visible, double ratio, VelloFloating? floating, InkPose? rested, int? view) {
    _grabHeld = false;
    _grabWaits = false;
    _dropHeld = false;
    final regrabbed = _regrabbed;
    _regrabbed = false;
    final merging = _merging;
    _merging = null;
    var screen = _screen;
    if (screen == null || view != screen.view) return false;
    if (floating != null && merging != null && merging.same(_main.shown?.key)) {
      screen = (main: _main.shown, transform: null, filter: ui.FilterQuality.none, float: null, view: screen.view);
      _screen = screen;
    }
    if (screen.main != null && !identical(screen.main, _main.shown)) return false;
    if (floating == null) return !regrabbed && _holdDrop(screen, ratio, rested);
    if (screen.float == null) return _holdGrab(screen, visible, ratio, floating);
    final held = _holdRegrab(screen, visible, ratio, floating, rested);
    if (_regrabbed) _merging = merging;
    return held;
  }

  bool _holdDrop(_Screen screen, double ratio, InkPose? rested) {
    final wanted = _main.wanted;
    if (wanted == null || wanted.same(_main.shown?.key) || !_showDragged(screen, wanted, ratio, rested)) return false;
    _showMain(screen);
    _merging = wanted;
    _dropHeld = true;
    _floatIdle?.cancel();
    _floatIdle = null;
    _float
      ..wanted = null
      ..busyReplies = 0;
    _lastFloatingPose = null;
    _pump(_main);
    return true;
  }

  bool _showDragged(_Screen screen, _Key wanted, double ratio, InkPose? rested) {
    final dragged = screen.float;
    final image = _float.shown;
    if (dragged == null || image == null || rested == null) return false;
    if (!image.key.fits || !image.key.sameContent(dragged.key) || !image.key.sameSize(wanted)) return false;
    final placement = _placement(image.key.pose!, rested, ratio);
    if (placement == null) return false;
    _float.covering = image..used = true;
    _floatTransform = placement.$1;
    _floatFilter = placement.$2;
    _draggedPose = rested;
    return true;
  }

  bool _holdRegrab(_Screen screen, List<VisibleTile> visible, double ratio, VelloFloating floating, InkPose? rested) {
    final key = _floatingKey(floating, ratio);
    if (key == null || !key.fits || rested == null) return false;
    final wanted = _main.wanted;
    if (visible.isEmpty ? screen.main != null : wanted == null) return false;
    _updateFloating(floating, ratio, committedShown: true);
    final ready = _float.covering != null;
    if (ready ? wanted == null || wanted.same(_main.shown?.key) : !_showDragged(screen, key, ratio, rested)) return false;
    _showMain(screen);
    _dropHeld = screen.main == null;
    _grabWaits = !ready;
    _regrabbed = !ready;
    if (ready) _rememberScreen(floating, screen.view);
    _pump(_main);
    return true;
  }

  bool _holdGrab(_Screen screen, List<VisibleTile> visible, double ratio, VelloFloating floating) {
    if (screen.float != null || screen.main == null || floating.pieces.isEmpty) return false;
    final key = _floatingKey(floating, ratio);
    if (key == null || !screen.main!.key.sameSize(key) || !_floatFits((key.width, key.height))) return false;
    if (visible.isNotEmpty && _main.wanted == null) return false;
    final ready = _floatingPlacement(_float.shown, key, floating.pose) != null;
    if (ready && visible.isEmpty) return false;
    if (!ready && !(key.fits && (_floatOpened || _float.opening))) return false;
    _updateFloating(floating, ratio, committedShown: false);
    _showMain(screen);
    _grabHeld = true;
    _grabWaits = !ready;
    _pump(_main);
    return true;
  }

  void _showMain(_Screen screen) {
    _mainSettle?.cancel();
    _mainSettle = null;
    _lastMotionWanted = null;
    _main.covering = screen.main?..used = true;
    _mainTransform = screen.transform;
    _mainFilter = screen.filter;
    shownFrames++;
  }

  void _rememberScreen(VelloFloating? floating, int? view) {
    final main = _main.covering, float = _float.covering;
    final whole = floating == null ? main != null : float != null;
    _screen = view == null || !whole || _mainKept != null
        ? null
        : (main: main, transform: _mainTransform, filter: _mainFilter, float: float, view: view);
  }

  _Motion? _motionPlacement(_Shown? shown, _Key wanted, double ratio, {bool recordReason = true}) {
    Null reject(String reason) {
      if (recordReason) {
        lastMotionRejectReason = reason;
        motionRejectReasons[reason] = (motionRejectReasons[reason] ?? 0) + 1;
      }
      return null;
    }

    if (shown == null) return reject('no_shown');
    final fromKey = shown.key;
    if (fromKey.width != wanted.width || fromKey.height != wanted.height || fromKey.ratio != wanted.ratio) {
      return reject('size_or_ratio_mismatch');
    }
    if (fromKey.placed.isEmpty || wanted.placed.isEmpty) return reject('no_tiles');
    final fromIndex = {for (final (i, placed) in fromKey.placed.indexed) placed.$1: i};
    final anchorTo = wanted.placed.where((placed) => fromIndex.containsKey(placed.$1)).firstOrNull;
    if (anchorTo == null) return reject('anchor_missing');
    final anchorFrom = fromKey.placed[fromIndex[anchorTo.$1]!];
    if (anchorFrom.$2 != anchorTo.$2 || anchorFrom.$4 != 0 || anchorTo.$4 != 0) {
      return reject('anchor_version_mismatch');
    }
    final s = anchorTo.$3 / anchorFrom.$3;
    if (!s.isFinite || s <= 0.5 || s >= 2.0) return reject('scale_out_of_range');
    final ox = anchorTo.$5 - anchorFrom.$5 * s;
    final oy = anchorTo.$6 - anchorFrom.$6 * s;
    if (!ox.isFinite || !oy.isFinite) return reject('non_finite_offset');

    const slack = 1e-3, sliver = 0.5, border = 1.0;
    final width = fromKey.width.toDouble(), height = fromKey.height.toDouble();
    final view = ui.Rect.fromLTRB(-ox / s, -oy / s, (width - ox) / s, (height - oy) / s);
    final newLeft = view.left < -slack, newTop = view.top < -slack;
    final newRight = view.right > width + slack, newBottom = view.bottom > height + slack;
    final kept = ui.Rect.fromLTRB(
      newLeft ? (ox + border * s).ceilToDouble() : 0,
      newTop ? (oy + border * s).ceilToDouble() : 0,
      newRight ? (ox + (width - border) * s).floorToDouble() : width,
      newBottom ? (oy + (height - border) * s).floorToDouble() : height,
    );
    var cut = false;
    final used = List.filled(fromKey.placed.length, false);
    var last = -1;
    for (final (i, to) in wanted.placed.indexed) {
      final (id, version, scale, angle, dx, dy) = to;
      final at = fromIndex[id];
      if (at == null) {
        if (angle != 0 || wanted.inks[i].reaches(kept, to)) return reject('new_tile_in_kept_part');
        cut = true;
        continue;
      }
      if (at < last) return reject('tile_order_mismatch');
      last = at;
      used[at] = true;
      final (_, fromVersion, fromScale, fromAngle, fromDx, fromDy) = fromKey.placed[at];
      if (fromVersion != version || angle != 0 || fromAngle != 0) return reject('tile_version_mismatch');
      final errDx = dx - (ox + fromDx * s);
      final errDy = dy - (oy + fromDy * s);
      final maxErr = math.sqrt(errDx * errDx + errDy * errDy) + fromKey.inks[at].extent * (fromScale * s - scale).abs();
      if (!maxErr.isFinite || maxErr > 1 / 64) return reject('transform_error');
    }
    for (final (i, from) in fromKey.placed.indexed) {
      final (id, _, scale, angle, dx, dy) = from;
      if (angle != 0) return reject('rotated_tile');
      final ink = fromKey.inks[i];
      if (!used[i]) {
        if (wanted.resting.contains(id)) return reject('omitted_tile_floating');
        if (ink.reaches(view.deflate(sliver), from)) return reject('omitted_tile_in_view');
        continue;
      }
      final bounds = ink.bounds!;
      final left = dx + bounds.left * scale, top = dy + bounds.top * scale;
      final right = dx + bounds.right * scale, bottom = dy + bounds.bottom * scale;
      if (right > view.left && left < view.right && bottom > view.top && top < view.bottom &&
          (newLeft && left < border || newTop && top < border ||
              newRight && right >= width - border || newBottom && bottom >= height - border)) {
        cut = true;
      }
    }
    if (cut && kept.isEmpty) return reject('nothing_kept');
    final keptLogical = cut
        ? ui.Rect.fromLTRB(kept.left / ratio, kept.top / ratio, kept.right / ratio, kept.bottom / ratio)
        : null;

    final dxLogical = ox / ratio;
    final dyLogical = oy / ratio;
    if (s == 1.0) {
      final wholePx = (ox - ox.roundToDouble()).abs() < 1e-3 && (oy - oy.roundToDouble()).abs() < 1e-3;
      return (
        transform: Matrix4.translationValues(dxLogical, dyLogical, 0),
        filter: wholePx ? ui.FilterQuality.none : ui.FilterQuality.low,
        kept: keptLogical,
      );
    }
    return (
      transform: Matrix4(s, 0, 0, 0, 0, s, 0, 0, 0, 0, 1, 0, dxLogical, dyLogical, 0, 1),
      filter: ui.FilterQuality.low,
      kept: keptLogical,
    );
  }

  Matrix4? _floatTransform;
  ui.FilterQuality _floatFilter = ui.FilterQuality.none;

  void _updateFloating(VelloFloating? floating, double ratio, {required bool committedShown}) {
    final lane = _float..covering = null;
    _floatTransform = null;
    if (floating == null) {
      lane.wanted = null;
      lane.busyReplies = 0;
      _lastFloatingPose = null;
      if (lane.target != null || lane.opening) {
        _floatIdle ??= Timer(floatingIdleDelay, _closeFloating);
      }
      return;
    }
    _floatIdle?.cancel();
    _floatIdle = null;
    final size = _size(ratio);
    if (size == null || !_floatFits(size)) {
      lane.wanted = null;
      lane.busyReplies = 0;
      if (lane.target != null || lane.opening) _closeFloating();
      return;
    }
    prepareFloating(ratio: ratio);
    final key = _floatOpened ? _floatingKey(floating, ratio) : null;
    if (key == null) {
      lane.wanted = null;
      lane.busyReplies = 0;
      return;
    }
    final shown = lane.shown;
    final placement = committedShown ? _floatingPlacement(shown, key, floating.pose) : null;
    final reachesPastScreen = key.pose != floating.pose;
    lane.wanted = placement != null && reachesPastScreen && key.sameContent(shown!.key) ? shown.key : key;
    if (placement != null) {
      lane.covering = shown!..used = true;
      _floatTransform = placement.$1;
      _floatFilter = placement.$2;
      floatingFrames++;
      if (_lastFloatingPose != floating.pose) floatingPoses++;
      _lastFloatingPose = floating.pose;
    }
    _pump(lane);
  }

  static (Matrix4?, ui.FilterQuality)? _floatingPlacement(_Shown? shown, _Key wanted, InkPose pose) =>
      shown != null && shown.key.fits && (wanted.fits ? shown.key.samePicture(wanted) : shown.key.sameContent(wanted))
          ? _placement(shown.key.pose!, pose, wanted.ratio)
          : null;

  static (Matrix4?, ui.FilterQuality)? _placement(InkPose from, InkPose to, double ratio) {
    if (from == to) return (null, ui.FilterQuality.none);
    final (x0, y0, a0, b0, c0, d0) = from;
    final (x, y, a1, b1, c1, d1) = to;
    if ((a0, b0, c0, d0) == (a1, b1, c1, d1)) {
      final dx = ((x - x0) * ratio).roundToDouble() / ratio, dy = ((y - y0) * ratio).roundToDouble() / ratio;
      return (Matrix4.translationValues(dx, dy, 0), ui.FilterQuality.none);
    }
    final det = a0 * d0 - b0 * c0;
    final (a, b) = ((a1 * d0 - b1 * c0) / det, (b1 * a0 - a1 * b0) / det);
    final (c, d) = ((c1 * d0 - d1 * c0) / det, (d1 * a0 - c1 * b0) / det);
    final even = math.sqrt(math.pow(a + d, 2) + math.pow(c - b, 2)), odd = math.sqrt(math.pow(a - d, 2) + math.pow(c + b, 2));
    if (!((even - odd).abs() > 1.6 && even + odd < 2.5)) return null;
    return (
      Matrix4(a, c, 0, 0, b, d, 0, 0, 0, 0, 1, 0, x - (a * x0 + b * y0), y - (c * x0 + d * y0), 0, 1),
      ui.FilterQuality.low,
    );
  }

  Widget? get layer {
    final shown = _main.covering;
    if (shown == null) return null;
    final texture = Texture(textureId: _main.textures[shown.slot], filterQuality: _mainFilter);
    final transform = _mainTransform;
    return IgnorePointer(
      child: transform == null ? texture : ClipRect(
              clipper: switch (_mainKept) { final kept? => _KeptClipper(kept), _ => null },
              clipBehavior: Clip.hardEdge,
              child: Transform(transform: transform, child: texture),
            ),
    );
  }

  Widget? get floatingLayer {
    final shown = _float.covering;
    if (shown == null) return null;
    final texture = Texture(textureId: _float.textures[shown.slot], filterQuality: _floatFilter);
    final transform = _floatTransform;
    return IgnorePointer(child: ClipRect(child: transform == null ? texture : Transform(transform: transform, child: texture)));
  }

  (int, int)? _size(double ratio) {
    if (!opened || !orderAllows) return null;
    final w = viewport.width * ratio, h = viewport.height * ratio;
    if (!w.isFinite || !h.isFinite) return null;
    final width = w.round(), height = h.round();
    if ((w - width).abs() > 1e-6 || (h - height).abs() > 1e-6 || width <= 0 || height <= 0 ||
        width > _effectiveMaxSide || height > _effectiveMaxSide ||
        _laneBytes(width, height) > _effectiveBudgetBytes) {
      return null;
    }
    return (width, height);
  }

  bool _place(List<_Placed> placed, VisibleTile tile, double scale, double angle, double dx, double dy) {
    final ink = _ink[tile.id];
    if (ink == null || ink.tile == null) return false;
    if (tile.contentGeneration case final generation? when ink.generation != generation) return false;
    if (!(scale > 0 && scale < 1e6 && dx.abs() < 1e7 && dy.abs() < 1e7 && angle.isFinite)) return false;
    placed.add((tile.id, ink.version, scale, angle, dx, dy));
    return true;
  }

  _Key? _keyFor(List<VisibleTile> visible, double ratio, {List<BigInt> resting = const []}) {
    final size = _size(ratio);
    if (size == null || visible.isEmpty) return null;
    final placed = <_Placed>[];
    for (final tile in visible) {
      final t = tile.transform;
      if (!_place(placed, tile, t.scale * ratio, 0, t.translateX * ratio, t.translateY * ratio)) return null;
    }
    return _Key(size.$1, size.$2, placed,
        inks: [for (final tile in visible) _ink[tile.id]!], resting: resting, ratio: ratio);
  }

  _Key? _floatingKey(VelloFloating floating, double ratio) {
    final size = _size(ratio);
    if (size == null) return null;
    final angle = floating.angle;
    final (sin, cos) = angle == 0 ? (0.0, 1.0) : (math.sin(angle), math.cos(angle));
    final k = floating.scale, held = floating.at;
    final box = MatrixUtils.transformRect(
        Matrix4(k * cos, k * sin, 0, 0, -k * sin, k * cos, 0, 0, 0, 0, 1, 0, held.dx, held.dy, 0, 1), floating.box);
    final view = (ui.Offset.zero & viewport).deflate(_floatingMargin);
    final fits = !box.isEmpty && box.width <= view.width && box.height <= view.height;
    double inward(double before, double after) =>
        ((before > 0 ? before : math.min(after, 0.0)) * ratio).roundToDouble() / ratio;
    final at = fits
        ? held + ui.Offset(inward(view.left - box.left, view.right - box.right), inward(view.top - box.top, view.bottom - box.bottom))
        : held;
    final placed = <_Placed>[];
    for (final piece in floating.pieces) {
      final t = piece.transform;
      final (x, y) = (k * t.translateX, k * t.translateY);
      final dx = (at.dx + cos * x - sin * y) * ratio, dy = (at.dy + sin * x + cos * y) * ratio;
      if (!_place(placed, piece, k * t.scale * ratio, angle, dx, dy)) return null;
    }
    return _Key(size.$1, size.$2, placed,
        pose: floating.poseAt(at),
        stretching: floating.stretch?.drag,
        content: [
          for (final (i, piece) in floating.pieces.indexed)
            (piece.id, placed[i].$2, piece.transform.scale, piece.transform.translateX, piece.transform.translateY),
        ],
        fits: fits,
        ratio: ratio);
  }

  static const _floatingMargin = 2.0;

  static const _maxRuns = 1024;

  static (VelloInkTile, ui.Rect)? _inkTile(VisibleTile tile, HighlighterOverlap overlap, bool darkPaper) {
    final styles = tile.changedStyles;
    if (styles == null || styles.isEmpty || styles.any((run) => run.color >>> 24 != 0xff)) return null;
    final ink = VelloInk.of(tile.changedMesh!, styles, overlap: overlap, darkPaper: darkPaper, layerLimit: _maxRuns);
    if (ink == null || ink.colors.length > _maxRuns) return null;
    final blends = [
      for (final layer in ink.layers)
        for (var f = layer.fillStart; f < layer.fillEnd; f++) layer.blend,
    ];
    final runs = <VelloInkRun>[];
    var contour = 0, point = 0;
    for (var f = 0; f < ink.colors.length; f++) {
      final count = ink.fillCounts[f];
      runs.add(VelloInkRun(color: ink.colors[f], tint: VelloInk.tintOf(blends[f], ink.colors[f]), outlineStart: contour, outlineCount: count,
          outlinePointStart: point));
      for (var c = contour; c < contour + count; c++) {
        point += ink.counts[c] * 2;
      }
      contour += count;
    }
    var lowX = double.infinity, lowY = double.infinity;
    var highX = double.negativeInfinity, highY = double.negativeInfinity;
    for (var i = 0; i + 1 < ink.points.length; i += 2) {
      final x = ink.points[i], y = ink.points[i + 1];
      if (x < lowX) lowX = x;
      if (y < lowY) lowY = y;
      if (x > highX) highX = x;
      if (y > highY) highY = y;
    }
    if (!lowX.isFinite || !lowY.isFinite || !highX.isFinite || !highY.isFinite) return null;
    return (
      VelloInkTile(id: tile.id, points: ink.points, counts: ink.counts, runs: runs),
      ui.Rect.fromLTRB(lowX, lowY, highX, highY),
    );
  }

  bool _working(_Lane lane) => lane.floating ? _floatOpened : opened;

  void _pump(_Lane lane) {
    if (!lane.floating && (_grabWaits || (_mainSettle?.isActive ?? false))) return;
    final key = lane.wanted;
    if (lane.busy || lane.retry != null || !_working(lane) || key == null || key.same(lane.shown?.key)) return;
    if (lane.floating && _floatingPlacement(lane.shown, key, key.pose!) != null) {
      final awaitsFrame = !lane.shown!.used;
      final wouldCutOffInk = !key.fits && key.sameContent(lane.shown!.key);
      if (awaitsFrame || wouldCutOffInk) return;
    }
    lane.busy = true;
    unawaited(_render(lane, key));
  }

  bool _current(_Lane lane, _Key key) {
    if (lane.floating) return key.samePicture(lane.wanted);
    final wanted = lane.wanted;
    if (wanted == null) return false;
    if (key.same(wanted)) return true;
    return _motionPlacement(_Shown(0, 0, key), wanted, wanted.ratio, recordReason: false) != null;
  }

  Future<void> _render(_Lane lane, _Key key) async {
    final target = lane.target!;
    void fail(String reason) {
      if (lane.target != target) return;
      lane.floating ? _failFloating(reason) : _fail(reason);
    }

    try {
      final changed = <VelloInkTile>[];
      final versions = <BigInt, int>{};
      for (final (id, version, _, _, _, _) in key.placed) {
        if (lane.sent[id] == version || versions.containsKey(id)) continue;
        changed.add(_ink[id]!.tile!);
        versions[id] = version;
      }
      final generation = ++lane.generation;
      final transport = _transport!;
      final frame = await _core.render(target, generation, key.width, key.height, changed,
          [for (final (id, _, _, _, _, _) in key.placed) id, ...key.resting],
          [
            for (final (id, _, scale, angle, dx, dy) in key.placed)
              VelloPlacement(tile: id, scale: scale, angle: angle, dx: dx, dy: dy),
          ]);
      if (_closed || lane.target != target || !_working(lane)) return;
      switch (frame.status) {
        case VelloDirectStatus.ready:
          lane.busyReplies = 0;
          if (!lane.floating) _pressureStreak = 0;
          _rememberSent(lane, key, versions);
          lane.rendered++;
          if (!_current(lane, key)) {
            lane.lateFrames++;
            _core.discard(target, frame.slot, generation);
            return;
          }
          final retire = [for (final b in lane.bound) if (b.used) (b.slot, b.generation)];
          final drop = [for (final b in lane.bound) if (!b.used) (b.slot, b.generation)];
          if (lane.shown case final last? when !last.used) lane.shown = null;
          lane.bound.clear();
          await transport.present(target, frame.slot, generation,
              retire: retire, drop: drop, width: key.width, height: key.height);
          if (lane.target != target || !_working(lane)) return;
          final shown = _Shown(frame.slot, generation, key);
          lane.bound.add(shown);
          lane.shown = shown;
          _frames.changed(FrameReason.texture);
        case VelloDirectStatus.busy:
          _rememberSent(lane, key, versions);
          if (lane.shown case final unused? when !unused.used) {
            lane.shown = null;
            lane.bound.remove(unused);
            await transport.dropUnused(target, unused.slot, unused.generation);
            return;
          }
          if (++lane.busyReplies >= 32) {
            fail('the compositor did not retire shared images');
          } else {
            lane.retry = Timer(const Duration(milliseconds: 16), () {
              lane.retry = null;
              _pump(lane);
              _frames.changed(FrameReason.texture);
            });
          }
        case VelloDirectStatus.stale:
        case VelloDirectStatus.lost:
        case VelloDirectStatus.gone:
        case VelloDirectStatus.invalid:
          fail('the GPU renderer refused a frame: ${frame.status.name}');
      }
    } catch (error) {
      fail(error is DirectUnavailable ? error.reason : '$error');
    } finally {
      lane.busy = false;
      _pump(lane);
    }
  }

  void _rememberSent(_Lane lane, _Key key, Map<BigInt, int> versions) {
    final kept = {for (final (id, _, _, _, _, _) in key.placed) id, ...key.resting};
    lane.sent.removeWhere((id, _) => !kept.contains(id));
    lane.sent.addAll(versions);
  }

  static bool _isPermanentCapabilityRefusal(String reason) {
    final lower = reason.toLowerCase();
    return lower.contains('software adapter') ||
        lower.contains('no vulkan adapter') ||
        lower.contains('lacks vk_') ||
        lower.contains('does not export') ||
        lower.contains('opaque fd') ||
        lower.contains('opengl lacks ') ||
        lower.contains('opengl runs on another gpu or driver') ||
        lower.contains('no direct transport') ||
        lower.contains('no texture plugin');
  }

  void _fail(String reason) {
    if (failure != null || _closed) return;
    failure = reason;
    _report(DirectUnavailable(reason), 'vello texture');
    _shut();
    if (_isPermanentCapabilityRefusal(reason)) {
      _permanentFailure = true;
    } else {
      _scheduleRecovery();
    }
    _frames.changed(FrameReason.texture);
  }

  void _report(DirectUnavailable refusal, String library) {
    if (mode == DirectMode.force) FlutterError.reportError(FlutterErrorDetails(exception: refusal, library: library));
  }

  void _shut() {
    _floatIdle?.cancel();
    _floatIdle = null;
    _mainSettle?.cancel();
    _mainSettle = null;
    _lastMotionWanted = null;
    _mainTransform = null;
    final transport = _transport;
    for (final lane in [_main, _float]) {
      lane.openEpoch++;
      final (target, closed) = (lane.target, lane.failure != null);
      lane.reset();
      if (transport != null && target != null && !closed) unawaited(_trackClose(_closeLane(transport, target)));
    }
  }

  void _failFloating(String reason) {
    final lane = _float;
    if (lane.failure != null || _closed) return;
    lane
      ..failure = reason
      ..forget();
    _report(DirectUnavailable(reason), 'vello floating texture');
    final (transport, target) = (_transport, lane.target);
    if (transport != null && target != null) unawaited(_trackClose(_closeLane(transport, target)));
    _frames.changed(FrameReason.texture);
  }

  Future<void> _trackClose(Future<void> work) {
    _pendingCloses.add(work);
    return work.whenComplete(() => _pendingCloses.remove(work));
  }

  Future<void> _closeCore(int target) async {
    try {
      await _core.close(target);
    } catch (error) {
      _report(error is DirectUnavailable ? error : DirectUnavailable('$error'), 'vello texture close');
    }
  }

  Future<void> _closeLane(InkTextureTransport transport, int target) async {
    try {
      await transport.close(target);
    } catch (_) {
    } finally {
      await _closeCore(target);
    }
  }

  Future<void> flushCloses() async {
    while (_pendingOpens.isNotEmpty || _pendingCloses.isNotEmpty) {
      await Future.wait([
        ...List<Future<void>>.of(_pendingOpens),
        ...List<Future<void>>.of(_pendingCloses),
      ]);
    }
  }

  Future<Map<String, Object?>> platformStats() => _stats(_main);

  Future<Map<String, Object?>> floatingStats() => _stats(_float);

  Future<Map<String, Object?>> globalStats() async {
    final transport = _transport;
    return transport == null ? const {} : transport.stats(0);
  }

  Future<Map<String, Object?>> _stats(_Lane lane) async {
    final (transport, target) = (_transport, lane.target);
    return transport == null || target == null || _closed ? const {} : transport.stats(target);
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    if (_closed) {
      await flushCloses();
      return;
    }
    _closed = true;
    _retryPressureAfterOpen = false;
    _retryRecoveryAfterOpen = false;
    _recovery?.cancel();
    _recovery = null;
    _pressureTimer?.cancel();
    _pressureTimer = null;
    _floatIdle?.cancel();
    _floatIdle = null;
    _mainSettle?.cancel();
    _mainSettle = null;
    _lastMotionWanted = null;
    _mainTransform = null;
    final transport = _transport;
    for (final lane in [_main, _float]) {
      lane.openEpoch++;
      final (target, failed) = (lane.target, lane.failure != null);
      lane.reset();
      if (transport != null && target != null && !failed) {
        unawaited(_trackClose(_closeLane(transport, target)));
      }
    }
    await flushCloses();
  }
}

class _KeptClipper extends CustomClipper<ui.Rect> {
  const _KeptClipper(this.kept);

  final ui.Rect kept;

  @override
  ui.Rect getClip(ui.Size size) => kept;

  @override
  bool shouldReclip(_KeptClipper old) => old.kept != kept;
}

class VelloGlCollector extends StatelessWidget {
  const VelloGlCollector({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || !Platform.isLinux) return child;
    return ValueListenableBuilder<int?>(
      valueListenable: ChannelInkTransport.shared.collectorTextureId,
      builder: (_, textureId, child) => _TextureCollectorBox(textureId: textureId, child: child),
      child: child,
    );
  }
}

class _TextureCollectorBox extends SingleChildRenderObjectWidget {
  const _TextureCollectorBox({required this.textureId, super.child});

  final int? textureId;

  @override
  _RenderTextureCollectorBox createRenderObject(BuildContext context) => _RenderTextureCollectorBox(textureId);

  @override
  void updateRenderObject(BuildContext context, _RenderTextureCollectorBox renderObject) {
    renderObject.textureId = textureId;
  }
}

class _RenderTextureCollectorBox extends RenderProxyBox {
  _RenderTextureCollectorBox(this._textureId);

  int? _textureId;
  set textureId(int? value) {
    if (_textureId == value) return;
    _textureId = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, ui.Offset offset) {
    super.paint(context, offset);
    if (_textureId case final id?) {
      context.addLayer(TextureLayer(
        rect: const ui.Rect.fromLTWH(0, 0, 1, 1),
        textureId: id,
        freeze: false,
        filterQuality: ui.FilterQuality.none,
      ));
    }
  }
}

class DirectVelloTiles extends VelloTiles {
  DirectVelloTiles(super.frames, {this.fallback}) : super(preferGpu: false);

  final VelloTiles? fallback;
  VelloTexture? texture;
  final _fallbackContent = <BigInt, VisibleTile>{};
  bool _fallbackActive = false;
  bool _hadDirectCoverage = false;

  bool _fallbackLive = false;

  @override
  set viewport(ui.Size size) {
    texture?.viewport = size;
    fallback?.viewport = size;
  }

  @override
  bool get moving => _fallbackActive && (fallback?.moving ?? false);

  bool usedInLastPaint = false;
  int _directDraws = 0;
  int _gpuReadbackDraws = 0;
  int _cpuReadbackDraws = 0;
  int _misses = 0;

  @override
  VelloPresentationPath get activePath {
    if (_directDraws > 0) {
      return (_gpuReadbackDraws > 0 || _cpuReadbackDraws > 0 || _misses > 0)
          ? VelloPresentationPath.mixed
          : VelloPresentationPath.gpuDirect;
    }
    if (_gpuReadbackDraws > 0) {
      return (_cpuReadbackDraws > 0 || _misses > 0)
          ? VelloPresentationPath.mixed
          : VelloPresentationPath.gpuReadback;
    }
    if (_cpuReadbackDraws > 0) {
      return _misses > 0 ? VelloPresentationPath.mixed : VelloPresentationPath.cpuReadback;
    }
    return VelloPresentationPath.unavailable;
  }

  @override
  bool get leftToTexture => usedInLastPaint;

  @override
  bool get directEligible => texture?.eligible ?? false;

  @override
  bool get coversCommittedWithTexture => texture?.covering ?? false;

  @override
  ui.Rect? get keptByTexture => texture?.kept;

  @override
  bool get holdsScreen => texture?.holdsScreen ?? false;

  @override
  bool get showsFloating => texture?.showsFloating ?? false;

  @override
  InkPose? get draggedPose => texture?.draggedPose;

  @visibleForTesting
  int skippedTiles = 0;

  VelloFloating? _floating;
  int? _view;
  InkPose? _rested;

  @override
  set floating(VelloFloating? value) {
    _floating = value;
    fallback?.floating = value;
  }

  @override
  void showView(int? revision, {InkPose? rested}) {
    _view = revision;
    _rested = rested;
  }

  @override
  set onRetainedLost(void Function()? value) {
    super.onRetainedLost = value;
    fallback?.onRetainedLost = value;
  }

  @override
  void prepareFloating() => texture?.prepareFloating();

  @override
  bool get canPaintFloating => texture?.coversFloating ?? false;

  @override
  bool paintFloating() {
    if (!(texture?.coversFloating ?? false)) return false;
    usedInLastPaint = true;
    _directDraws++;
    return true;
  }

  @override
  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle()}) {
    usedInLastPaint = false;
    _directDraws = 0;
    _gpuReadbackDraws = 0;
    _cpuReadbackDraws = 0;
    _misses = 0;
    final live = visible.isNotEmpty && visible.last.id == VelloTiles.liveId;
    texture?.writing = live;
    texture?.update(live ? visible.sublist(0, visible.length - 1) : visible, ratio,
        floating: _floating, rested: _rested, view: _view, style: style);
    final fallback = this.fallback;
    if (fallback == null) return;
    final pieces = _floating?.pieces ?? const <VisibleTile>[];
    var fbSame = pieces.isEmpty && _fallbackContent.length == visible.length;
    for (final tile in visible) {
      if (tile.changedMesh != null) {
        _fallbackContent[tile.id] = tile;
        fbSame = false;
      } else if (tile.clonedFrom case final srcId?) {
        final src = _fallbackContent[srcId];
        if (src != null) {
          _fallbackContent[tile.id] = VisibleTile(
            id: tile.id,
            transform: tile.transform,
            bounds: tile.bounds,
            changedMesh: src.changedMesh,
            changedStyles: src.changedStyles,
            contentGeneration: tile.contentGeneration,
          );
        }
        fbSame = false;
      } else if (fbSame && !_fallbackContent.containsKey(tile.id)) {
        fbSame = false;
      }
    }
    if (!fbSame) {
      final ids = {
        for (final tile in visible) tile.id,
        for (final piece in pieces) piece.id,
      };
      _fallbackContent.removeWhere((id, _) => !ids.contains(id));
    }
    final covers = texture?.covering ?? false;
    _hadDirectCoverage = _hadDirectCoverage || covers;
    if (covers || (!_hadDirectCoverage && (texture?.eligible ?? false))) {
      if (_fallbackActive || live || _fallbackLive) {
        fallback.update(live ? [visible.last] : const [], ratio, style: style);
      }
      _fallbackActive = false;
      _fallbackLive = live;
      return;
    }
    fallback.update(
      _fallbackActive
          ? visible
          : [
              for (final tile in visible)
                VisibleTile(
                  id: tile.id,
                  transform: tile.transform,
                  bounds: tile.bounds,
                  changedMesh: _fallbackContent[tile.id]?.changedMesh,
                  changedStyles: _fallbackContent[tile.id]?.changedStyles,
                  contentGeneration: tile.contentGeneration ?? _fallbackContent[tile.id]?.contentGeneration,
                ),
            ],
      ratio,
      style: style,
    );
    _fallbackActive = true;
    _fallbackLive = false;
  }

  @override
  VelloInk? inkOf(BigInt id) => _fallbackActive ? fallback?.inkOf(id) : null;

  @override
  bool hasRetainedGeneration(
    BigInt id,
    BigInt generation, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    bool darkPaper = false,
  }) {
    if (_fallbackContent[id]?.contentGeneration != generation) return false;
    if (_fallbackActive) {
      return fallback?.hasRetainedGeneration(id, generation, overlap: overlap, darkPaper: darkPaper) ?? false;
    }
    return hasRetainedInk(id, overlap: overlap, darkPaper: darkPaper);
  }

  @override
  bool hasRetainedInk(
    BigInt id, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    bool darkPaper = false,
  }) {
    final t = texture;
    if (t == null || !t.hasRetainedInk(id)) return false;
    final fb = fallback;
    if (fb == null) return true;
    if (!_fallbackContent.containsKey(id)) return false;
    if (_fallbackActive && !fb.hasRetainedInk(id, overlap: overlap, darkPaper: darkPaper)) {
      return false;
    }
    return true;
  }

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) {
    if (tile.id == VelloTiles.liveId) return fallback?.canPaint(tile, ratio, interim: interim) ?? false;
    return (texture?.covering ?? false) ||
        (_fallbackActive && (fallback?.canPaint(tile, ratio, interim: interim) ?? false));
  }

  bool _paintFallback(ui.Canvas canvas, VisibleTile tile, double ratio, {required bool interim}) {
    final fb = fallback;
    if (fb == null) {
      _misses++;
      return false;
    }
    final gpuBefore = fb.debugGpuDraws;
    final cpuBefore = fb.debugCpuDraws;
    final drew = fb.paint(canvas, tile, ratio, interim: interim);
    if (!drew) {
      _misses++;
      return false;
    }
    _gpuReadbackDraws += fb.debugGpuDraws - gpuBefore;
    _cpuReadbackDraws += fb.debugCpuDraws - cpuBefore;
    return true;
  }

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    if (tile.id == VelloTiles.liveId) {
      return _paintFallback(canvas, tile, ratio, interim: interim);
    }
    if (texture?.covering ?? false) {
      usedInLastPaint = true;
      _directDraws++;
      skippedTiles++;
      return true;
    }
    if (!_fallbackActive) {
      _misses++;
      return false;
    }
    return _paintFallback(canvas, tile, ratio, interim: interim);
  }

  @override
  int get ready => (texture?.coveredTiles ?? 0) + (_fallbackActive ? (fallback?.ready ?? 0) : 0);

  @override
  int get gpuTiles => fallback?.gpuTiles ?? 0;

  @override
  int get debugDraws => fallback?.debugDraws ?? 0;

  @override
  void relieve() {
    texture?.relieve();
    fallback?.relieve();
    onRetainedLost?.call();
  }

  @override
  void dispose() {
    _fallbackContent.clear();
    _fallbackActive = false;
    fallback?.dispose();
    super.dispose();
    unawaited(texture?.dispose());
    texture = null;
  }
}
