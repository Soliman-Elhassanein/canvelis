import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show FlutterError, FlutterErrorDetails, ValueNotifier, kIsWeb, listEquals, visibleForTesting;
import 'package:flutter/rendering.dart' show PaintingContext, RenderProxyBox, TextureLayer;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart' show MethodCall, MethodChannel, MissingPluginException, PlatformException;
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' as frb show PlatformInt64Util, Uint64List;

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart';
import '../../src/rust/scene.dart' as core show Transform;
import '../../src/rust/scene.dart' show VisibleTile;
import '../../src/rust/stroke.dart' show Mesh;
import 'frame_owner.dart';
import 'picture_memory.dart';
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
  Future<VelloDirectFrame> render(
      int target, int generation, List<VelloInkTile> changed, List<BigInt> keep, VelloPicture picture);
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
  Future<VelloDirectFrame> render(
          int target, int generation, List<VelloInkTile> changed, List<BigInt> keep, VelloPicture picture) =>
      Future(() => _submit(target, generation, changed, keep, picture));

  Future<VelloDirectFrame> _submit(
          int target, int generation, List<VelloInkTile> changed, List<BigInt> keep, VelloPicture picture) =>
      velloDirectRender(
          target: frb.PlatformInt64Util.from(target),
          generation: frb.PlatformInt64Util.from(generation),
          changed: changed,
          keep: uint64ListFromBigInts(keep),
          picture: picture);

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
  _Ink(this.tile, this.version, this.bounds, this.generation, this.glow, {this.refused, this.shared});

  final VelloInkTile? tile;
  final int version;
  final ui.Rect? bounds;
  final BigInt? generation;
  final _Glow? glow;
  final (BigInt, int)? shared;
  final String? refused;
  late final parts = VelloTexture._parts(tile!);

  ui.Rect on(double scale, double dx, double dy) => ui.Rect.fromLTRB(
      bounds!.left * scale + dx, bounds!.top * scale + dy, bounds!.right * scale + dx, bounds!.bottom * scale + dy);

  bool reaches(ui.Rect area, double scale, double dx, double dy) => outlinesIn(area, scale, dx, dy, 1) != 0;

  int outlinesIn(ui.Rect area, double scale, double dx, double dy, int limit) {
    var found = 0;
    if (!on(scale, dx, dy).overlaps(area)) return 0;
    final near = ui.Rect.fromLTRB(
        (area.left - dx) / scale, (area.top - dy) / scale, (area.right - dx) / scale, (area.bottom - dy) / scale);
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
      if (right > near.left && left < near.right && bottom > near.top && top < near.bottom && ++found >= limit) break;
      first = end;
    }
    return found;
  }
}

typedef _Placed = (BigInt, int, double, double, double, double);

class _Key {
  _Key(this.width, this.height, this.placed,
      {this.inks = const [],
      this.bases = const [],
      this.resting = const [],
      this.pages = noPages,
      this.mark,
      this.turn = 0,
      this.pose,
      this.stretching,
      this.content = const [],
      this.fits = false,
      this.ratio = 1});

  final int width;
  final int height;
  final List<_Placed> placed;
  final List<_Ink> inks;
  List<BigInt?> bases;
  final List<(BigInt, int)> resting;
  final InkPages pages;
  final InkMark? mark;
  final int turn;
  List<PageGlow> glow = const [];
  final InkPose? pose;
  final int? stretching;
  final List<(BigInt, int, double, double, double)> content;
  final bool fits;
  final double ratio;

  late final _at = {for (final (i, placed) in placed.indexed) placed.$1: i};

  int? versionOf(BigInt id) => switch (_at[id]) {
    final at? => placed[at].$2,
    _ => null,
  };

  BigInt? baseOf(BigInt id) => switch (_at[id]) {
    final at? => bases[at],
    _ => null,
  };

  void rebase(BigInt id, BigInt from, BigInt to) {
    if (baseOf(id) == from) bases[_at[id]!] = to;
  }

  BigInt? generationOf(BigInt id) => switch (_at[id]) {
    final at? => inks[at].generation,
    _ => null,
  };

  bool sameSize(_Key other) => width == other.width && height == other.height && ratio == other.ratio;

  bool same(_Key? other) =>
      other != null &&
      width == other.width &&
      height == other.height &&
      listEquals(pages.rects, other.pages.rects) &&
      listEquals(placed, other.placed);

  bool sameTints(_Key other) => inks.indexed.every((at) => switch ((at.$2.glow, other._at[placed[at.$1].$1])) {
        (final glow?, final there?) => switch (other.inks[there].glow) {
            final kept? => (glow.overlap, glow.darkPaper) == (kept.overlap, kept.darkPaper),
            _ => true,
          },
        _ => true,
      });

  bool sameInk(_Key other) =>
      placed.length == other.placed.length &&
      placed.indexed.every((at) => (at.$2.$1, at.$2.$2) == (other.placed[at.$1].$1, other.placed[at.$1].$2));

  bool sameContent(_Key? other) => other != null && sameSize(other) && listEquals(content, other.content);

  bool samePicture(_Key? other) =>
      sameContent(other) || stretching != null && stretching == other?.stretching && sameSize(other!);

  bool matchesStretch(_Key target, InkPose? rested) {
    if (rested == null || stretching == null || stretching != target.stretching || !sameSize(target) || !target.fits) {
      return false;
    }
    final from = pose!, to = target.pose!;
    if (from.$4 != 0 || from.$5 != 0 || to.$4 != 0 || to.$5 != 0 ||
        from.$3 == 0 || from.$6 == 0 || to.$3 == 0 || to.$6 == 0 ||
        (to.$3, to.$4, to.$5, to.$6) != (rested.$3, rested.$4, rested.$5, rested.$6)) {
      return false;
    }
    if (from.$3 == to.$3 && from.$6 == to.$6 && sameContent(target)) return true;
    if (inks.length != target.inks.length) return false;
    for (final (i, ink) in inks.indexed) {
      final p = placed[i], q = target.placed[i];
      if ((p.$3, p.$4, p.$5, p.$6) != (ratio, 0.0, from.$1 * ratio, from.$2 * ratio) ||
          (q.$3, q.$4, q.$5, q.$6) != (ratio, 0.0, to.$1 * ratio, to.$2 * ratio)) {
        return false;
      }
      final a = ink.tile!, b = target.inks[i].tile!;
      if (a.id != b.id || !listEquals(a.counts, b.counts) || !listEquals(a.runs, b.runs) ||
          a.points.length != b.points.length) {
        return false;
      }
      for (var j = 0; j < a.points.length; j += 2) {
        if (a.points[j] / from.$3 != b.points[j] / to.$3 ||
            a.points[j + 1] / from.$6 != b.points[j + 1] / to.$6) {
          return false;
        }
      }
    }
    return true;
  }
}

class _Shown {
  _Shown(this.slot, this.generation, this.key);

  final int slot;
  final int generation;
  final _Key key;
  bool used = false;
}

({double scale, double x, double y})? inkMoved(InkMark? from, InkMark? to) {
  if (from == null || to == null || from.id != to.id) return null;
  final scale = to.scale / from.scale;
  final x = to.x - from.x * scale, y = to.y - from.y * scale;
  return scale.isFinite && scale > 0 && x.isFinite && y.isFinite ? (scale: scale, x: x, y: y) : null;
}

typedef _Motion = ({Matrix4? transform, ui.FilterQuality filter, ui.Rect? kept, Set<BigInt> wrong, bool exposed, bool urgent});

typedef _Piece = ({VisibleTile tile, InkMark mark, int turn, BigInt? base});

typedef _Screen = ({_Shown? main, Matrix4? transform, ui.FilterQuality filter, _Shown? float, int view});

class _Lane {
  _Lane({required this.floating});

  final bool floating;
  int? target;
  List<int> textures = const [];
  final sent = <BigInt, int>{};
  var generation = 0;
  _Key? wanted;
  _Key? rendering;
  _Shown? shown;
  _Shown? covering;
  _Shown? _bound;
  bool busy = false;
  bool opening = false;
  int openEpoch = 0;
  Timer? retry;
  int busyReplies = 0;
  int fullReplies = 0;
  (int, int)? size;

  String? failure;
  int rendered = 0;
  int lateFrames = 0;

  Future<void> present(InkTextureTransport transport, int slot, _Key key) {
    final bound = _bound;
    if (shown case final last? when !last.used) shown = null;
    _bound = null;
    return transport.present(target!, slot, generation,
        retire: [if (bound != null && bound.used) (bound.slot, bound.generation)],
        drop: [if (bound != null && !bound.used) (bound.slot, bound.generation)],
        width: key.width, height: key.height);
  }

  void presented(int slot, _Key key) => shown = _bound = _Shown(slot, generation, key);

  Future<void>? dropUnused(InkTextureTransport transport) {
    final unused = shown;
    if (unused == null || unused.used) return null;
    shown = null;
    _bound = null;
    return transport.dropUnused(target!, unused.slot, unused.generation);
  }

  Future<bool> open(VelloTexture view, InkTextureTransport transport) async {
    opening = true;
    final epoch = ++openEpoch;
    VelloDirectTarget? native;
    try {
      native = await view._core.open().catchError((Object error) => throw _Recovery.classify('$error'));
      final id = native.id.toInt();
      if (epoch != openEpoch) {
        native = null;
        await view._close(id);
        return false;
      }
      transport.onFailed = (id, reason) {
        if (id == target) view._recovery.lost(this, reason);
      };
      final slots = await transport.open(native);
      if (epoch != openEpoch) {
        native = null;
        await view._close(id, transport);
        return false;
      }
      if (!floating) view._configure(native);
      textures = slots;
      target = id;
      return true;
    } catch (_) {
      if (native != null) await view._close(native.id.toInt(), transport);
      if (epoch != openEpoch) return false;
      rethrow;
    } finally {
      opening = false;
      if (!floating) view._recovery.opened();
    }
  }

  void release(VelloTexture view, {String? failed}) {
    openEpoch++;
    final id = failure == null ? target : null;
    failure = failed;
    size = null;
    retry?.cancel();
    retry = null;
    shown = covering = _bound = null;
    if (failed == null) {
      target = null;
      textures = const [];
      sent.clear();
      wanted = null;
      busyReplies = fullReplies = 0;
    }
    if (id != null) unawaited(view._close(id, view._transport));
  }
}

class _Recovery {
  _Recovery(this.view);

  final VelloTexture view;
  Timer? retry;
  Timer? _holding;
  Timer? _firstWarning;
  int attempts = 0;
  int _pressureStreak = 0;
  bool relieved = false;
  bool _permanent = false;
  bool _afterOpen = false;
  String? failure;

  void warn() {
    if (!view.memory.hidden && _firstWarning == null) {
      _firstWarning = Timer(view.pressureCooldown, () => _firstWarning = null);
      return;
    }
    _firstWarning?.cancel();
    _firstWarning = null;
    relieve();
  }

  void resume() {
    if (relieved && retry == null) unawaited(_recover());
  }

  void relieve() {
    if (view._closed) return;
    relieved = true;
    view.memory.gpuShare = 0;
    _pressureStreak = (_pressureStreak + 1).clamp(1, 4);
    _stop();
    view._shut();
    if (!view.memory.hidden && !_permanent && (failure == null || attempts < VelloTexture.maxRecoveries)) {
      retry = Timer(view.pressureCooldown * (1 << (_pressureStreak - 1)), _recover);
    }
    view._frames.changed(FrameReason.texture);
  }

  void failed(DirectUnavailable refusal) {
    failure = refusal.reason;
    if (refusal is! _TargetUnavailable) {
      _permanent = true;
    } else if (!_permanent && attempts < VelloTexture.maxRecoveries && retry == null && !relieved) {
      retry = Timer(view.recoveryDelay * (1 << attempts), _recover);
    }
  }

  int floatFailures = 0;

  void lost(_Lane lane, String reason, {bool counts = true}) {
    if (lane.floating) {
      if (lane.failure != null || view._closed) return;
      if (counts) floatFailures++;
      lane.release(view, failed: reason);
      view._report(DirectUnavailable(reason), 'vello floating texture');
      view._frames.changed(FrameReason.texture);
      return;
    }
    if (failure != null || view._closed) return;
    final refusal = classify(reason);
    view._report(refusal, 'vello texture');
    _stop();
    view._shut();
    failed(refusal);
    view._frames.changed(FrameReason.texture);
  }

  void wait(_Lane lane, {bool full = false}) {
    if (!full && ++lane.busyReplies >= 32) return lost(lane, 'the compositor did not retire shared images');
    if (full) view.letGo(Kept.spare, 0);
    final delay = full ? view.recoveryDelay * (1 << math.min(lane.fullReplies++, 4)) : const Duration(milliseconds: 16);
    lane.retry = Timer(delay, () {
      lane.retry = null;
      view._pump(lane);
      if (!full) view._frames.changed(FrameReason.texture);
    });
  }

  void opened() {
    if (!_afterOpen) return;
    _afterOpen = false;
    if (retry == null && view._main.target == null) scheduleMicrotask(_recover);
  }

  Future<void> _recover() async {
    retry = null;
    final transport = view._transport;
    if (view._closed || _permanent || transport == null || view._main.target != null ||
        (relieved && view.memory.hidden)) {
      return;
    }
    if (failure != null && attempts >= VelloTexture.maxRecoveries) {
      relieved = false;
      return;
    }
    if (view._main.opening) {
      _afterOpen = true;
      return;
    }
    final pressure = relieved;
    final binding = SchedulerBinding.instance;
    if (!binding.framesEnabled) {
      binding.addPostFrameCallback((_) {
        attempts = 0;
        if (pressure == relieved) unawaited(_recover());
      });
      return;
    }
    if (view.writing) {
      retry = Timer(view.recoveryDelay, _recover);
      return;
    }
    if (failure != null) attempts++;
    try {
      if (!await view._openLane(view._main, transport)) return;
      failure = null;
      relieved = false;
    } catch (error) {
      if (view._closed || pressure != relieved) return;
      relieved = false;
      final refusal = error is DirectUnavailable ? error : _TargetUnavailable('$error');
      view._report(refusal, 'vello texture');
      failed(refusal);
    }
    view._frames.changed(FrameReason.texture);
  }

  void presented() {
    if (attempts == 0) return;
    _holding ??= Timer(view.heldAfter, () {
      _holding = null;
      attempts = 0;
    });
  }

  void _stop() {
    _holding?.cancel();
    _holding = null;
    retry?.cancel();
    retry = null;
    _afterOpen = false;
  }

  void dispose() {
    _firstWarning?.cancel();
    _stop();
  }

  static DirectUnavailable classify(String reason) =>
      _isPermanentCapabilityRefusal(reason) ? DirectUnavailable(reason) : _TargetUnavailable(reason);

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
}

class VelloTexture implements PictureHolder {
  VelloTexture({
    required this._frames,
    PictureMemory? memory,
    this.mode = DirectMode.on,
    this._core = const RustDirectCore(),
    this._transport,
    this.recoveryDelay = const Duration(milliseconds: 250),
    this.pressureCooldown = const Duration(seconds: 5),
    this.floatingIdleDelay = const Duration(seconds: 2),
    this.motionSettleDelay = const Duration(milliseconds: 80),
    this.staleLimit = const Duration(seconds: 5),
    this.heldAfter = const Duration(seconds: 10),
    this.maxSideLimit,
    this.budgetBytesLimit,
  }) : memory = memory ?? PictureMemory() {
    this.memory.join(this, onWarning: _recovery.warn, onResume: _recovery.resume);
  }

  static const maxRecoveries = 3;
  static const _farZoom = 1.5;

  final Duration recoveryDelay;
  final Duration pressureCooldown;
  final Duration floatingIdleDelay;
  final Duration motionSettleDelay;
  final Duration staleLimit;
  final Duration heldAfter;
  final PictureMemory memory;
  final int? maxSideLimit;
  final int? budgetBytesLimit;

  late final _recovery = _Recovery(this);
  int get recoveries => _recovery.attempts;

  String? adapter;
  Timer? _floatIdle;
  Timer? _mainSettle;
  Timer? _staleSince;
  bool _tooLate = false;
  bool _unseen = false;
  bool _exact = false;
  bool _whole = false;
  int _turn = 0;
  int _lastExactTurn = 0;
  BigInt? _presentationEpoch;
  int _freshInkThrough = 0;
  int _paintedTurn = 0;
  Map<BigInt, int> _wrongSince = const {};
  InkMark? _mark;
  InkPages _pages = noPages;
  final _added = <_Piece>[];
  final _changes = <({int turn, InkMark mark, ChangedInk area})>[];
  bool repairDropEdits = const bool.fromEnvironment('VELLO_REPAIR_DROP_EDITS', defaultValue: true);
  ({int view, InkMark mark, int turn})? _drop;
  bool _repairingDrop = false;
  ui.Rect? _patch;
  ui.Path? orderedInkClip;
  bool get exactMain => _exact && _main.covering != null;
  List<ui.RRect> openings = const [];
  ui.Rect? get patch => _patch;
  _Key? _lastMotionWanted;
  Matrix4? _mainTransform;
  ui.FilterQuality _mainFilter = ui.FilterQuality.none;
  ui.Rect? _mainKept;

  String? lastMotionRejectReason;

  final Map<String, int> motionRejectReasons = {};

  String? lastRefuseReason;

  final Map<String, int> refuseReasons = {};
  int _maxSide = 8192;
  int _budgetBytes = 0;
  int _slots = 3;
  List<VisibleTile>? _lastTiles;
  List<VisibleTile>? _lastPieces;
  VelloStyle? _lastStyle;
  double? _lastRatio;

  bool writing = false;

  int get _effectiveMaxSide => maxSideLimit == null ? _maxSide : math.min(_maxSide, maxSideLimit!);
  int get _effectiveBudgetBytes => math.min(_budgetBytes, memory.limit ~/ 2);
  int _laneBytes(int width, int height) => width * height * 4 * (_slots + 1);
  int _heldBy(_Lane lane) => switch (lane.size) {
    (final width, final height) => _laneBytes(width, height),
    null => 0,
  };

  @override
  int get bytes => _heldBy(_main) + _heldBy(_float);

  @override
  void letGo(Kept rank, int bytes) {
    if (rank == Kept.spare && _floatIdle != null && _float.size != null) _closeFloating();
  }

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

  Future<void> open() async {
    if (_main.target != null || _main.opening || _closed || _recovery.relieved) return;
    try {
      if (mode == DirectMode.off) throw const DirectUnavailable('direct presentation is off');
      final transport = _transport ??= _platformHasTransport ? ChannelInkTransport.shared : null;
      if (transport == null) throw const DirectUnavailable('no transport for this platform');
      if (await _openLane(_main, transport)) _frames.changed(FrameReason.texture);
    } catch (error) {
      if (_closed || _recovery.relieved) return;
      final refusal = error is DirectUnavailable ? error : _TargetUnavailable('$error');
      _recovery.failed(refusal);
      if (mode == DirectMode.force) throw refusal;
    }
  }

  void relieve() => _recovery.relieve();

  void _configure(VelloDirectTarget target) {
    _slots = target.slots;
    _maxSide = target.maxSide;
    final budget = target.budgetBytes.toInt();
    _budgetBytes = math.min(budget, budgetBytesLimit ?? budget);
    memory.cardBudget = _budgetBytes;
    adapter = target.adapter;
  }

  Future<bool> _openLane(_Lane lane, InkTextureTransport transport) {
    final future = lane.open(this, transport);
    final settled = future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _pendingOpens.add(settled);
    settled.whenComplete(() => _pendingOpens.remove(settled));
    return future;
  }

  void prepareFloating({double? ratio}) {
    final transport = _transport;
    if (!opened || _recovery.relieved || transport == null || _float.target != null || _float.opening || _float.failure != null) {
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
      if (!_closed && opened && !_recovery.relieved) {
        _recovery.lost(_float, error is DirectUnavailable ? error.reason : '$error');
      }
    }));
  }

  void _closeFloating() {
    _floatIdle?.cancel();
    _floatIdle = null;
    _reshapeHome = null;
    final failed = _float.failure;
    if (failed == null && _float.shown != null) _recovery.floatFailures = 0;
    _float.release(this);
    if (_recovery.floatFailures >= maxRecoveries) _float.failure = failed;
  }

  @visibleForTesting
  int? get targetId => _main.target;

  bool get opened => _main.target != null && failure == null && !_closed;

  bool get _floatOpened => opened && _float.target != null && _float.failure == null;

  final _ink = <BigInt, _Ink>{};
  var _version = 0;
  bool _closed = false;

  bool orderAllows = false;
  _Key? _reshapeHome;
  _ReshapePainter? _reshape;

  ui.Size viewport = ui.Size.zero;

  String? get failure => _recovery.failure;

  String? get floatingFailure => _float.failure;

  int get rendered => _main.rendered;
  int shownFrames = 0;
  int get lateFrames => _main.lateFrames;

  int get floatingRendered => _float.rendered;

  @visibleForTesting
  ({int? target, int generation, int? bound, bool? used, int busy, bool regrabbed}) get debugFloating => (
    target: _float.target,
    generation: _float.generation,
    bound: _float._bound?.generation,
    used: _float._bound?.used,
    busy: _float.busyReplies,
    regrabbed: _regrabbed,
  );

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

  static const _traceSelection = bool.fromEnvironment('SELECTION_RECOLOR_BREAKDOWN');
  int? _motionWrong;

  @visibleForTesting
  Map<String, int?> get debugSelectionMotion => {
    'turn': _turn,
    'painted_turn': _paintedTurn,
    'shown_turn': _main.shown?.key.turn,
    'wanted_turn': _main.wanted?.turn,
    'rendering_turn': _main.rendering?.turn,
    'shown_resting': _main.shown?.key.resting.length,
    'wanted_resting': _main.wanted?.resting.length,
    'pending_changes': _changes.length,
    'motion_wrong': _motionWrong,
    'tracked_wrong': _wrongSince.length,
  };

  bool get outdated => _held || _wrongSince.isNotEmpty || _repairingDrop && _patch != null;

  bool get exactCovering => _main.covering != null && _exact && !coversFloating;

  Matrix4? get moved => _mainTransform;

  List<PageGlow> get glow => _main.covering?.key.glow ?? const [];

  set glow(List<PageGlow> value) => _main.wanted?.glow = value;

  List<VisibleTile> get added => _main.covering == null || _held
      ? const []
      : [
          for (final (:tile, :mark, turn: _, base: _) in _added)
            if (inkMoved(mark, _mark) case final moved?)
              VisibleTile(
                id: tile.id,
                transform: core.Transform(
                  scale: tile.transform.scale * moved.scale,
                  translateX: tile.transform.translateX * moved.scale + moved.x,
                  translateY: tile.transform.translateY * moved.scale + moved.y,
                ),
                bounds: tile.bounds,
                addedMesh: tile.addedMesh,
                addedStyles: tile.addedStyles,
              ),
        ];

  bool get coversFloating => showsFloating || (_grabHeld && _main.covering != null);

  @visibleForTesting
  bool get holdsScreen => _held;

  bool get showsFloating => _float.covering != null || (_regrabbed && _reshape != null);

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
    bool drawn(Mesh mesh, core.Transform? at) =>
        at != null && (mesh.indices.isNotEmpty || mesh.outlineCounts.isNotEmpty);
    final live = drawn(frame.activeMesh, frame.activeTransform) ||
        frame.pages.any((page) => drawn(page.activeMesh, page.activeTransform));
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
    return _Ink(built.tile, ++_version, built.bounds, generation,
        glows ? (source: content, overlap: style.overlap, darkPaper: darkPaper) : null,
        refused: built.refused);
  }

  _Ink _copied(_Ink from, VisibleTile to, VelloStyle style) {
    final glow = switch (from.glow) {
      (:final source, :final overlap, :final darkPaper) => (
        source: VisibleTile(id: to.id, transform: to.transform, bounds: to.bounds,
            changedMesh: source.changedMesh, changedStyles: source.changedStyles),
        overlap: overlap,
        darkPaper: darkPaper,
      ),
      null => null,
    };
    if (!_glowFits(glow, style)) return _built(glow!.source, style, to.contentGeneration);
    final tile = from.tile;
    return _Ink(tile == null ? null : VelloInkTile(id: to.id, points: tile.points, counts: tile.counts, runs: tile.runs),
        ++_version, from.bounds, to.contentGeneration, glow, refused: from.refused,
        shared: tile != null && from.refused == null && from.generation != null && to.contentGeneration != null
            ? from.shared ?? (tile.id, from.version)
            : null);
  }

  void update(List<VisibleTile> visible, double ratio,
      {VelloFloating? floating, InkPose? rested, int? view, InkMark? mark, ChangedInk? changed, InkPages pages = noPages,
      bool transformedGrab = false, bool selected = false, BigInt? presentationEpoch,
      VelloStyle style = const VelloStyle()}) {
    if (_closed) return;
    _lastRatio = ratio;
    memory.gpuShare = switch (_fitting(ratio)) {
      final size? => _laneBytes(size.$1, size.$2) * (_floatFits(size) ? 2 : 1),
      null => 0,
    };
    _turn++;
    if (selected) {
      _freshInkThrough = _turn + 1;
    } else if (_presentationEpoch != null && presentationEpoch != null && presentationEpoch != _presentationEpoch) {
      _freshInkThrough = _turn;
    }
    _presentationEpoch = presentationEpoch;
    if (_traceSelection) _motionWrong = null;
    _mark = mark;
    _pages = pages;
    _unseen = false;
    final oldest = _main.shown?.key ?? _main.rendering;
    _patch = null;
    orderedInkClip = null;
    _changes.removeWhere((change) => oldest == null || change.turn <= oldest.turn || change.mark.id != mark?.id);
    if (mark != null && changed != null && oldest != null) {
      _changes.add((turn: _turn, mark: mark, area: changed));
    }
    _added.removeWhere((piece) => oldest == null || piece.turn <= oldest.turn);
    final pieces = floating?.pieces ?? const <VisibleTile>[];
    final previous = _main.wanted;
    final reuse = previous != null && identical(visible, _lastTiles) && identical(pieces, _lastPieces) &&
        _lastStyle?.overlap == style.overlap && identical(_lastStyle?.darkPaper, style.darkPaper) &&
        previous.ratio == ratio && previous.mark == mark && changed == null &&
        identical(previous.pages.of, pages.of) && listEquals(previous.pages.rects, pages.rects) &&
        _size(ratio) == (previous.width, previous.height);
    if (!reuse) {
      _lastTiles = visible;
      _lastPieces = pieces;
      _lastStyle = style;
      if (mark != null) {
        _added.addAll([for (final tile in visible) if (tile.addedMesh != null) (tile: tile, mark: mark, turn: _turn, base: tile.base)]);
      }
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
            _ink[tile.id] = _copied(src, tile, style);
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
    }
    final drawable = pieces.every((piece) => _ink[piece.id]?.tile != null && _ink[piece.id]?.refused == null);
    final stillExact = reuse && _exact && identical(_main.covering, _main.shown);
    final main = _main..covering = null;
    _mainTransform = null;
    _mainFilter = ui.FilterQuality.none;
    _mainKept = null;
    _exact = _whole = false;
    if (!reuse) {
      main.wanted = drawable
          ? _keyFor(visible, ratio, resting: [for (final piece in pieces) (piece.id, _ink[piece.id]!.version)])
          : null;
    }
    if (main.wanted == null) main.busyReplies = 0;
    _float.covering = null;
    _draggedPose = null;
    if (repairDropEdits && floating == null && view != null && mark != null && !writing) {
      if (rested != null) {
        _repairingDrop = false;
        if (changed != null || _drop?.view != view || _drop?.mark != mark) {
          _drop = (view: view, mark: mark, turn: _turn);
        }
      } else if (_drop != null) {
        _repairingDrop = _repairingDrop || changed != null;
        if (!_repairingDrop) _drop = null;
      }
    } else {
      _drop = null;
      _repairingDrop = false;
    }
    _held = _holdScreen(visible, ratio, floating, rested, view, transformedGrab);
    if (floating?.stretch?.drag != _reshapeHome?.stretching) _reshapeHome = null;
    if (_held) return;
    final shown = main.shown;
    if (shown != null && (stillExact || shown.key.same(main.wanted))) {
      _mainSettle?.cancel();
      _mainSettle = null;
      _lastMotionWanted = null;
      _stopWaiting();
      _added.clear();
      _changes.clear();
      shown.key.bases = main.wanted!.bases;
      _wrongSince = const {};
      _paintedTurn = 0;
      main.covering = shown..used = true;
      _exact = _whole = true;
      _lastExactTurn = _turn;
      if (_repairingDrop) {
        _repairingDrop = false;
        _drop = null;
      }
      shownFrames++;
    } else if (_repairingDrop) {
      _mainSettle?.cancel();
      _mainSettle = null;
      _lastMotionWanted = null;
      _stopWaiting();
      _wrongSince = const {};
      if (shown != null && main.wanted != null && _repairDrop(shown.key, main.wanted!, view)) {
        main.covering = shown..used = true;
        shownFrames++;
      }
      _paintedTurn = _turn;
      _pump(main);
    } else if (main.wanted case final wanted?) {
      _followReturned(wanted);
      _added.removeWhere((piece) =>
          wanted.versionOf(piece.tile.id) != null && shown?.key.versionOf(piece.tile.id) == wanted.versionOf(piece.tile.id));
      final motion = _tooLate ? _reject('picture_too_late', true) : _motionPlacement(shown?.key, wanted);
      _wrongSince = {for (final id in motion?.wrong ?? const <BigInt>{}) id: _wrongSince[id] ?? _turn};
      final editing = _changes.isNotEmpty && floating == null && rested == null;
      final clipFallback = selected && main.busy && !writing && _added.isEmpty && pages.rects.isEmpty &&
          motion != null && motion.wrong.isNotEmpty && shown != null && shown.key.mark == mark && shown.key.sameSize(wanted) &&
          _changes.every((change) => !change.area.onlyAdded);
      final fits = motion != null && editing && _fitPatch(wanted, motion.kept, clipFallback: clipFallback);
      final outdatedEdit = editing && !fits &&
          _changes.any((change) => !change.area.onlyAdded && change.turn <= _freshInkThrough);
      if (motion != null && (!outdatedEdit || _patch != null)) {
        if (motion.wrong.isEmpty || fits || _patch != null) {
          _paintedTurn = 0;
          _stopWaiting();
        } else {
          _staleSince ??= Timer(staleLimit, () {
            _tooLate = true;
            _frames.changed(FrameReason.texture);
          });
        }
        _whole = motion.kept == null && motion.wrong.isEmpty && _added.isEmpty;
        main.covering = shown!..used = true;
        _mainTransform = motion.transform;
        _mainFilter = motion.filter;
        _mainKept = motion.kept;
        shownFrames++;
        final moved = _lastMotionWanted == null || !main.wanted!.same(_lastMotionWanted);
        _lastMotionWanted = main.wanted;
        if (editing ? !fits || motion.exposed || _added.length > 64 : motion.urgent) {
          _mainSettle?.cancel();
          _mainSettle = null;
          _pump(main);
        } else if ((editing ? changed != null : moved) || (_mainSettle == null && !main.busy)) {
          _settleMain(editing ? const Duration(milliseconds: 250) : motionSettleDelay);
        }
      } else {
        _mainSettle?.cancel();
        _mainSettle = null;
        _lastMotionWanted = null;
        _staleSince?.cancel();
        _staleSince = null;
        _pump(main);
      }
    } else {
      _mainSettle?.cancel();
      _mainSettle = null;
      _lastMotionWanted = null;
      _stopWaiting();
    }
    if (main.covering == null) {
      _paintedTurn = _turn;
      _added.removeWhere((piece) => main.wanted?.baseOf(piece.tile.id) != piece.base);
    }
    _updateFloating(floating != null && pieces.isNotEmpty && drawable ? floating : null, ratio,
        committedShown: main.covering != null || visible.isEmpty);
    _rememberScreen(floating, view);
  }

  bool _repairDrop(_Key from, _Key wanted, int? view) {
    final drop = _drop!;
    if (drop.view != view || drop.mark != wanted.mark || from.mark != wanted.mark ||
        !from.sameSize(wanted) || from.pages.rects.isNotEmpty || wanted.pages.rects.isNotEmpty ||
        _added.isNotEmpty || _changes.isEmpty || _changes.last.turn <= drop.turn) {
      return false;
    }
    if (from.turn < drop.turn && !_changes.any((change) => change.turn == drop.turn)) return false;
    if (_changes.any((change) => change.mark != drop.mark || change.area.onlyAdded ||
        change.area.left >= change.area.right || change.area.top >= change.area.bottom)) {
      return false;
    }
    if (from.bases.contains(null) || wanted.bases.contains(null)) return false;
    bool unsafe(_Ink ink) => ink.glow != null || ink.refused != null;
    if (from.inks.any(unsafe) || wanted.inks.any(unsafe)) return false;
    _fitPatch(wanted, null, clipFallback: true);
    return _patch != null;
  }

  bool _fitPatch(_Key wanted, ui.Rect? kept, {required bool clipFallback}) {
    final ratio = wanted.ratio;
    ui.Rect? bounds;
    for (final (:area, :mark, turn: _) in _changes) {
      if (area.onlyAdded) continue;
      final moved = inkMoved(mark, wanted.mark);
      if (moved == null) return false;
      final box = ui.Rect.fromLTRB(
        (area.left * moved.scale + moved.x) * ratio,
        (area.top * moved.scale + moved.y) * ratio,
        (area.right * moved.scale + moved.x) * ratio,
        (area.bottom * moved.scale + moved.y) * ratio,
      );
      if (!box.isFinite) return false;
      bounds = bounds?.expandToInclude(box) ?? box;
    }
    if (bounds == null) return _added.isNotEmpty;
    final window = ui.Rect.fromLTWH(0, 0, wanted.width.toDouble(), wanted.height.toDouble());
    final part = ui.Rect.fromLTRB(bounds.left.floorToDouble() - 2, bounds.top.floorToDouble() - 2,
        bounds.right.ceilToDouble() + 2, bounds.bottom.ceilToDouble() + 2).intersect(window);
    if (part.isEmpty) return true;
    final fits = _withinPatchBudget(wanted, part, window);
    if (!fits && (!clipFallback || part == window)) return false;
    final patch = ui.Rect.fromLTRB(part.left / ratio, part.top / ratio, part.right / ratio, part.bottom / ratio)
        .intersect(kept ?? ui.Offset.zero & viewport);
    if (!patch.isEmpty) _patch = patch;
    return fits;
  }

  bool _withinPatchBudget(_Key wanted, ui.Rect part, ui.Rect window) {
    if (part.width * part.height * 8 > window.width * window.height) return false;
    var remaining = 2000;
    for (final (i, (_, _, scale, _, dx, dy)) in wanted.placed.indexed) {
      remaining -= wanted.inks[i].outlinesIn(part, scale, dx, dy, remaining + 1);
      if (remaining < 0) return false;
    }
    return true;
  }

  bool _holdScreen(List<VisibleTile> visible, double ratio, VelloFloating? floating, InkPose? rested, int? view,
      bool transformedGrab) {
    _grabHeld = false;
    _grabWaits = false;
    _dropHeld = false;
    final regrabbed = _regrabbed;
    _regrabbed = false;
    final reshape = _reshape;
    _reshape = null;
    final merging = _merging;
    _merging = null;
    var screen = _screen;
    if (screen == null || view != screen.view) return false;
    if (floating != null && merging != null && merging.same(_main.shown?.key)) {
      screen = (main: _main.shown, transform: null, filter: ui.FilterQuality.none, float: null, view: screen.view);
      _screen = screen;
      if (reshape != null) return _holdGrab(screen, visible, ratio, floating, transformedGrab);
    }
    if (screen.main != null && !identical(screen.main, _main.shown)) return false;
    if (reshape != null) {
      final wanted = _main.wanted;
      if (merging == null || wanted == null || rested == null || !_floatOpened ||
          !merging.sameSize(wanted) || merging.mark != wanted.mark || wanted.pages.rects.isNotEmpty) {
        return false;
      }
      if (floating == null) {
        if (regrabbed || rested != reshape.pose || !merging.same(wanted)) return false;
        _reshape = reshape;
      } else {
        if (floating.stretch != null || floating.scale != 1 || floating.pieces.isEmpty ||
            wanted.inks.any((ink) => ink.glow != null) ||
            floating.pieces.any((piece) => _ink[piece.id]?.glow != null)) {
          return false;
        }
        final key = _floatingKey(floating, ratio);
        if (key == null || !key.fits || regrabbed && !key.sameContent(_float.wanted)) return false;
        if (_floatingPlacement(_float.shown, key, floating.pose) != null) {
          return _holdRegrab(screen, visible, ratio, floating, rested);
        }
        final carried = reshape.carried(rested, floating.angle);
        if (carried == null) return false;
        _updateFloating(floating, ratio, committedShown: true);
        if (_float.wanted == null) return false;
        _reshape = carried;
        _grabWaits = _regrabbed = true;
      }
      _merging = merging;
      _showMain(screen);
      _pump(_main);
      return true;
    }
    if (floating == null) return !regrabbed && _holdDrop(screen, ratio, rested);
    if (screen.float == null) return _holdGrab(screen, visible, ratio, floating, transformedGrab);
    final held = _holdRegrab(screen, visible, ratio, floating, rested);
    if (_regrabbed) _merging = merging;
    return held;
  }

  bool _rotationCrossesInk(_Key? background, _Key wanted, InkPose? rested) {
    if (background == null || rested == null || rested.$4 == 0 && rested.$5 == 0 ||
        _changes.isEmpty || _changes.last.mark != wanted.mark || background.mark != wanted.mark) {
      return false;
    }
    final area = _changes.last.area;
    final ratio = wanted.ratio;
    final box = ui.Rect.fromLTRB(area.left * ratio, area.top * ratio, area.right * ratio, area.bottom * ratio);
    final first = wanted.inks.first.tile!.runs.first;
    if (!wanted.inks.any((ink) => ink.tile!.runs.any((run) => run.color != first.color || run.tint != first.tint))) {
      return false;
    }
    for (final (i, (_, _, scale, _, dx, dy)) in background.placed.indexed) {
      if (background.inks[i].reaches(box, scale, dx, dy)) return true;
    }
    return false;
  }

  bool _holdDrop(_Screen screen, double ratio, InkPose? rested) {
    final wanted = _main.wanted;
    final image = _float.shown;
    if (wanted == null || wanted.same(_main.shown?.key)) return false;
    final stretch = _float.wanted;
    if (image != null && stretch != null && stretch.stretching != null) {
      final matches = image.key.matchesStretch(stretch, rested);
      if (matches && !image.used && image.key.samePicture(screen.float?.key)) {
        screen = (main: screen.main, transform: screen.transform, filter: screen.filter, float: image, view: screen.view);
      }
      if (!matches || !_showDragged(screen, wanted, ratio, rested)) {
        final background = screen.main;
        if (!_floatOpened || background == null || screen.transform != null ||
            !wanted.sameSize(background.key) || !wanted.sameSize(image.key) || !wanted.sameSize(stretch) ||
            background.key.mark != wanted.mark || wanted.pages.rects.isNotEmpty ||
            background.key.inks.any((ink) => ink.glow != null) || wanted.inks.any((ink) => ink.glow != null) ||
            image.key.stretching != stretch.stretching || screen.float?.key.stretching != stretch.stretching ||
            rested == null) {
          return false;
        }
        final home = _reshapeHome;
        final cancelled = (rested.$3, rested.$4, rested.$5, rested.$6) == (1.0, 0.0, 0.0, 1.0);
        final source = cancelled && home != null && home.stretching == stretch.stretching && home.sameSize(stretch)
            ? home
            : stretch;
        _reshape = _ReshapePainter.from(source, rested);
        if (_reshape == null) return false;
      }
    } else if (_rotationCrossesInk(screen.main?.key, wanted, rested)) {
      if (!_fitPatch(wanted, null, clipFallback: false) || _patch == null) return false;
    } else if (!_showDragged(screen, wanted, ratio, rested)) {
      return false;
    }
    _screen = screen;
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

  bool _holdGrab(_Screen screen, List<VisibleTile> visible, double ratio, VelloFloating floating, bool transformedGrab) {
    if (screen.float != null || screen.main == null || floating.pieces.isEmpty) return false;
    final key = _floatingKey(floating, ratio);
    if (key == null || !screen.main!.key.sameSize(key) || !_floatFits((key.width, key.height))) return false;
    if (transformedGrab) return false;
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

  void _settleMain(Duration delay) {
    _mainSettle?.cancel();
    _mainSettle = Timer(delay, () {
      _mainSettle = null;
      if (!_closed) _pump(_main);
    });
  }

  void _showMain(_Screen screen) {
    _mainSettle?.cancel();
    _mainSettle = null;
    _lastMotionWanted = null;
    _main.covering = screen.main?..used = true;
    _whole = true;
    _mainTransform = screen.transform;
    _mainFilter = screen.filter;
    shownFrames++;
  }

  void _rememberScreen(VelloFloating? floating, int? view) {
    final main = _main.covering, float = _float.covering;
    final whole = floating == null ? main != null : float != null;
    _screen = view == null || !whole || main != null && !_whole
        ? null
        : (main: main, transform: _mainTransform, filter: _mainFilter, float: float, view: view);
  }

  Null _reject(String reason, bool record) {
    if (record) {
      lastMotionRejectReason = reason;
      motionRejectReasons[reason] = (motionRejectReasons[reason] ?? 0) + 1;
    }
    return null;
  }

  Null _refuse(String reason, bool record) {
    if (record) {
      lastRefuseReason = reason;
      refuseReasons[reason] = (refuseReasons[reason] ?? 0) + 1;
    }
    return null;
  }

  _Motion? _motionPlacement(_Key? from, _Key wanted, {bool record = true}) {
    if (from == null) return _reject('no_shown', record);
    final moved = inkMoved(from.mark, wanted.mark);
    if (moved == null) return _reject('other_canvas', record);
    if (from.ratio != wanted.ratio) return _reject('ratio', record);
    if (!from.sameTints(wanted)) return _reject('tint', record);
    if (!listEquals(from.resting, wanted.resting)) return _reject('dragged_ink', record);
    if ((from.bases.contains(null) || wanted.bases.contains(null)) && !from.sameInk(wanted)) {
      return _reject('unknown_ink', record);
    }

    const slack = 1e-3, sliver = 0.5, border = 1.0;
    final s = moved.scale, ratio = wanted.ratio;
    final ox = moved.x * ratio, oy = moved.y * ratio;
    final width = wanted.width.toDouble(), height = wanted.height.toDouble();
    final right = ox + from.width * s, bottom = oy + from.height * s;
    final view = ui.Rect.fromLTRB(0, 0, width, height);
    final kept = ui.Rect.fromLTRB(
      ox > slack ? (ox + border * s).ceilToDouble() : 0,
      oy > slack ? (oy + border * s).ceilToDouble() : 0,
      right < width - slack ? (right - border * s).floorToDouble() : width,
      bottom < height - slack ? (bottom - border * s).floorToDouble() : height,
    );
    final drawn = ui.Rect.fromLTRB(
      kept.left > 0 ? kept.left : double.negativeInfinity,
      kept.top > 0 ? kept.top : double.negativeInfinity,
      kept.right < width ? kept.right : double.infinity,
      kept.bottom < height ? kept.bottom : double.infinity,
    );
    var cut = false;
    final wrong = <BigInt>{};
    final fromIndex = {for (final (i, placed) in from.placed.indexed) placed.$1: i};
    for (final (i, to) in wanted.placed.indexed) {
      final (id, version, scale, _, dx, dy) = to;
      final ink = wanted.inks[i].on(scale, dx, dy);
      final base = wanted.bases[i];
      cut = cut || ink.overlaps(view) &&
          (ink.left < drawn.left || ink.top < drawn.top || ink.right > drawn.right || ink.bottom > drawn.bottom);
      if (fromIndex.remove(id) case final at?) {
        if (from.placed[at].$2 == version) from.bases[at] = base;
        if (from.bases[at] != base) wrong.add(id);
      } else if (!_added.any((piece) => piece.turn > from.turn && piece.tile.id == id && piece.base == base && piece.tile.addedAfter == 0) &&
          wanted.inks[i].reaches(kept, scale, dx, dy)) {
        wrong.add(id);
      }
    }
    for (final at in fromIndex.values) {
      final (id, _, scale, _, dx, dy) = from.placed[at];
      if (from.inks[at].reaches(view.deflate(sliver), scale * s, dx * s + ox, dy * s + oy)) wrong.add(id);
    }
    for (final (:tile, mark: _, :turn, :base) in _added) {
      if (turn > from.turn && wanted.baseOf(tile.id) != base) wrong.add(tile.id);
    }
    if (cut && kept.isEmpty) return _reject('nothing_kept', record);
    if (_traceSelection && record) _motionWrong = wrong.length;
    if (wrong.isNotEmpty && from.turn < _paintedTurn) return _reject('older_than_screen', record);

    final exposed = cut || s > _farZoom || s < 1 / _farZoom;
    final still = s == 1 && ox.abs() < slack && oy.abs() < slack;
    final wholePx = s == 1 && (ox - ox.roundToDouble()).abs() < slack && (oy - oy.roundToDouble()).abs() < slack;
    return (
      transform: still ? null : Matrix4(s, 0, 0, 0, 0, s, 0, 0, 0, 0, 1, 0, moved.x, moved.y, 0, 1),
      filter: wholePx ? ui.FilterQuality.none : ui.FilterQuality.low,
      kept: cut ? ui.Rect.fromLTRB(kept.left / ratio, kept.top / ratio, kept.right / ratio, kept.bottom / ratio) : null,
      wrong: wrong,
      exposed: exposed,
      urgent: exposed || wrong.isNotEmpty || _added.isNotEmpty,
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
      if (lane.target != null || lane.opening || lane.failure != null && _recovery.floatFailures < maxRecoveries) {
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
    if (floating.stretch?.x == 1 && floating.stretch?.y == 1) _reshapeHome = key;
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
    final transform = _mainTransform, key = shown.key;
    final resized = _main.wanted?.sameSize(key) == false;
    Widget clipped(Widget child) {
      if (orderedInkClip case final clip?) {
        child = ClipPath(clipper: _InkClipper(clip), clipBehavior: Clip.hardEdge, child: child);
      }
      if (_patch case final patch?) {
        child = ClipPath(clipper: _OpeningClipper(ui.RRect.fromRectAndRadius(patch, ui.Radius.zero)), clipBehavior: Clip.hardEdge, child: child);
      }
      for (final opening in openings) {
        child = ClipPath(clipper: _OpeningClipper(opening), child: child);
      }
      return IgnorePointer(child: child);
    }
    if (transform == null && !resized) return clipped(texture);
    final width = key.width / key.ratio, height = key.height / key.ratio;
    return clipped(
      ClipRect(
        clipper: switch (_mainKept) { final kept? => _KeptClipper(kept), _ => null },
        clipBehavior: Clip.hardEdge,
        child: Transform(
          transform: transform ?? Matrix4.identity(),
          child: !resized
              ? texture
              : OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: width,
                  maxWidth: width,
                  minHeight: height,
                  maxHeight: height,
                  child: texture,
                ),
        ),
      ),
    );
  }

  Widget? get floatingLayer {
    if (_reshape case final painter?) {
      return IgnorePointer(child: ClipRect(child: CustomPaint(painter: painter)));
    }
    final shown = _float.covering;
    if (shown == null) return null;
    final texture = Texture(textureId: _float.textures[shown.slot], filterQuality: _floatFilter);
    final transform = _floatTransform;
    return IgnorePointer(child: ClipRect(child: transform == null ? texture : Transform(transform: transform, child: texture)));
  }

  (int, int)? _size(double ratio, {bool record = false}) {
    if (!opened) return _refuse('not_opened', record);
    if (!orderAllows) return _refuse('order_not_allowed', record);
    return _fitting(ratio, record: record);
  }

  (int, int)? _fitting(double ratio, {bool record = false}) {
    if (!opened) return _refuse('not_opened', record);
    final w = viewport.width * ratio, h = viewport.height * ratio;
    if (!w.isFinite || !h.isFinite) return _refuse('size_not_finite', record);
    final width = w.round(), height = h.round();
    if (width <= 0 || height <= 0) return _refuse('empty_size', record);
    if ((w - width).abs() > 1e-6 || (h - height).abs() > 1e-6) return _refuse('size_not_whole', record);
    if (width > _effectiveMaxSide || height > _effectiveMaxSide) return _refuse('size_too_large', record);
    if (_laneBytes(width, height) > _effectiveBudgetBytes) return _refuse('over_budget', record);
    return (width, height);
  }

  bool _place(List<_Placed> placed, VisibleTile tile, double scale, double angle, double dx, double dy,
      {bool record = false}) {
    final ink = _ink[tile.id];
    if (ink == null) {
      _refuse('missing_ink', record);
      return false;
    }
    if (ink.tile == null || !record && ink.refused != null) {
      _refuse(ink.refused ?? 'missing_ink', record);
      return false;
    }
    if (tile.contentGeneration case final generation? when ink.generation != generation) {
      _refuse('old_content', record);
      return false;
    }
    if (!(scale > 0 && scale < 1e6)) {
      _refuse('extreme_zoom', record);
      return false;
    }
    if (!(dx.abs() < 1e7 && dy.abs() < 1e7 && angle.isFinite)) {
      _refuse('extreme_offset', record);
      return false;
    }
    placed.add((tile.id, ink.version, scale, angle, dx, dy));
    return true;
  }

  _Key? _keyFor(List<VisibleTile> visible, double ratio, {List<(BigInt, int)> resting = const []}) {
    final size = _size(ratio, record: true);
    if (size == null) return null;
    if (visible.isEmpty) return _refuse('no_tiles', true);
    if (visible.length + resting.length > maxTiles) return _refuse('too_many_tiles', true);
    final placed = <_Placed>[];
    var total = visible.length + resting.length;
    var translucent = false, highlighter = false;
    for (final tile in visible) {
      final ink = _ink[tile.id];
      if (ink != null) {
        highlighter |= ink.glow != null;
        if (ink.refused case final reason? when ink.tile != null) {
          if (visible.length == 1) return _refuse(reason, true);
          translucent |= reason == 'translucent_color';
          total += ink.parts.length - 1;
          if (total > maxTiles) return _refuse('too_many_tiles', true);
        }
      }
      final t = tile.transform;
      if (!_place(placed, tile, t.scale * ratio, 0, t.translateX * ratio, t.translateY * ratio, record: true)) {
        return null;
      }
    }
    if (translucent && highlighter) return _refuse('translucent_color', true);
    return _Key(size.$1, size.$2, placed,
        inks: [for (final tile in visible) _ink[tile.id]!],
        bases: [for (final tile in visible) tile.base],
        resting: resting,
        pages: _pages,
        mark: _mark,
        turn: _turn,
        ratio: ratio);
  }

  _Key? _floatingKey(VelloFloating floating, double ratio) {
    final size = _size(ratio);
    if (size == null || floating.pieces.length > maxTiles) return null;
    final angle = floating.angle;
    final (_, _, xx, xy, yx, yy) = floating.geometryPose;
    final held = floating.at;
    final box = MatrixUtils.transformRect(
        Matrix4(xx, yx, 0, 0, xy, yy, 0, 0, 0, 0, 1, 0, held.dx, held.dy, 0, 1), floating.box);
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
      final dx = (at.dx + xx * t.translateX + xy * t.translateY) * ratio;
      final dy = (at.dy + yx * t.translateX + yy * t.translateY) * ratio;
      if (!_place(placed, piece, floating.scale * t.scale * ratio, angle, dx, dy)) return null;
    }
    return _Key(size.$1, size.$2, placed,
        inks: floating.stretch == null ? const [] : [for (final piece in floating.pieces) _ink[piece.id]!],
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
  static const maxTiles = 32768;

  static ({VelloInkTile? tile, ui.Rect? bounds, String? refused}) _inkTile(
      VisibleTile tile, HighlighterOverlap overlap, bool darkPaper) {
    final styles = tile.changedStyles;
    if (styles == null || styles.isEmpty) return (tile: null, bounds: null, refused: 'no_styles');
    final translucent = styles.any((run) => run.color >>> 24 != 0xff);
    final ink = VelloInk.of(tile.changedMesh!, styles, overlap: overlap, darkPaper: darkPaper, frame: true);
    if (ink == null) return (tile: null, bounds: null, refused: 'not_drawable');
    final oversized = ink.points.length > VelloInk.maxFloats || ink.layers.length > _maxRuns;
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
      final start = point;
      for (var c = contour; c < contour + count; c++) {
        point += ink.counts[c] * 2;
      }
      if (point - start > VelloInk.maxFloats) return (tile: null, bounds: null, refused: 'not_drawable');
      contour += count;
    }
    var lowX = double.infinity, lowY = double.infinity;
    var highX = double.negativeInfinity, highY = double.negativeInfinity;
    for (var i = 0; i + 1 < ink.points.length; i += 2) {
      final x = ink.points[i], y = ink.points[i + 1];
      if (!x.isFinite || !y.isFinite) return (tile: null, bounds: null, refused: 'bounds_not_finite');
      if (x < lowX) lowX = x;
      if (y < lowY) lowY = y;
      if (x > highX) highX = x;
      if (y > highY) highY = y;
    }
    if (!lowX.isFinite || !lowY.isFinite || !highX.isFinite || !highY.isFinite) {
      return (tile: null, bounds: null, refused: 'bounds_not_finite');
    }
    return (
      tile: VelloInkTile(id: tile.id, points: ink.points, counts: ink.counts, runs: runs),
      bounds: ui.Rect.fromLTRB(lowX, lowY, highX, highY),
      refused: switch ((translucent, oversized, runs.length)) {
        (true, _, _) => 'translucent_color',
        (_, true, _) => 'not_drawable',
        (_, _, > _maxRuns) => 'too_many_runs',
        _ => null,
      },
    );
  }

  static List<VelloInkTile> _parts(VelloInkTile tile) {
    final runs = tile.runs;
    if (runs.length <= _maxRuns && tile.points.length <= VelloInk.maxFloats) return [tile];
    final parts = <VelloInkTile>[];
    var first = 0;
    while (first < runs.length) {
      final point = runs[first].outlinePointStart, contour = runs[first].outlineStart;
      var end = first + 1;
      int pointAt(int i) => i == runs.length ? tile.points.length : runs[i].outlinePointStart;
      while (end < runs.length && end - first < _maxRuns && pointAt(end + 1) - point <= VelloInk.maxFloats) {
        end++;
      }
      parts.add(VelloInkTile(
        id: tile.id,
        points: Float32List.sublistView(tile.points, point, pointAt(end)),
        counts: Uint32List.sublistView(tile.counts, contour, end == runs.length ? tile.counts.length : runs[end].outlineStart),
        runs: [
          for (var i = first; i < end; i++)
            VelloInkRun(color: runs[i].color, tint: runs[i].tint, outlineCount: runs[i].outlineCount,
                outlineStart: runs[i].outlineStart - contour, outlinePointStart: runs[i].outlinePointStart - point),
        ],
      ));
      first = end;
    }
    return parts;
  }

  bool _working(_Lane lane) => lane.floating ? _floatOpened : opened;

  void _pump(_Lane lane) {
    if (!lane.floating && (_grabWaits || _unseen || (_mainSettle?.isActive ?? false))) return;
    final key = lane.wanted;
    if (lane.fullReplies > 0 && key != null && lane.size != (key.width, key.height)) {
      lane.retry?.cancel();
      lane.retry = null;
    }
    if (lane.busy || lane.retry != null || !_working(lane) || key == null || key.same(lane.shown?.key)) return;
    if (lane.floating && _floatingPlacement(lane.shown, key, key.pose!) != null) {
      final awaitsFrame = !lane.shown!.used;
      final wouldCutOffInk = !key.fits && key.sameContent(lane.shown!.key);
      if (awaitsFrame || wouldCutOffInk) return;
    }
    lane
      ..busy = true
      ..rendering = key;
    unawaited(_render(lane, key));
  }

  bool _current(_Lane lane, _Key key) {
    if (lane.floating) return key.samePicture(lane.wanted);
    final wanted = lane.wanted;
    if (wanted == null) return false;
    if (key.same(wanted)) return true;
    if (_patch != null && _changes.any((change) =>
        change.turn > key.turn && change.turn <= _freshInkThrough && !change.area.onlyAdded)) {
      return false;
    }
    if (_repairingDrop) return false;
    final motion = _motionPlacement(key, wanted, record: false);
    return motion != null && !motion.wrong.any((id) => key.turn + 1 < (_wrongSince[id] ?? _turn + 1) && !_showsSame(id, key));
  }

  bool _showsSame(BigInt id, _Key key) => switch (_main.shown?.key) {
    final shown? =>
      shown.versionOf(id) == key.versionOf(id) &&
              !_added.any((piece) => piece.tile.id == id && piece.turn <= key.turn) ||
          shown.baseOf(id) != null && shown.baseOf(id) == key.baseOf(id),
    _ => false,
  };

  void _followReturned(_Key wanted) {
    for (final (:tile, mark: _, :turn, base: old) in _added.reversed.toList()) {
      final id = tile.id, base = wanted.baseOf(id), generation = tile.contentGeneration;
      if (old == null || base == null || base == old || generation == null || wanted.generationOf(id) != generation) continue;
      final later = [for (final piece in _added) if (piece.tile.id == id && piece.base == old && piece.turn > turn) piece];
      for (final key in [?_main.shown?.key, ?_main.rendering]) {
        if (later.every((piece) => key.turn < piece.turn)) key.rebase(id, old, base);
      }
      _added.removeWhere(later.contains);
      for (final (i, piece) in _added.indexed) {
        if (piece.tile.id == id && piece.base == old) {
          _added[i] = (tile: piece.tile, mark: piece.mark, turn: piece.turn, base: base);
        }
      }
    }
  }

  Future<void> _render(_Lane lane, _Key key) async {
    final target = lane.target!;
    void fail(String reason) {
      if (lane.target != target) return;
      _recovery.lost(lane, reason);
    }

    try {
      final changed = <VelloInkTile>[];
      final versions = <BigInt, int>{};
      (BigInt, int) fill(BigInt id, int version) {
        final shared = _ink[id]?.shared;
        if (shared != null && (_ink[shared.$1]?.version ?? lane.sent[shared.$1]) == shared.$2) return shared;
        return (id, version);
      }
      final keep = <BigInt>{
        for (final (id, version, _, _, _, _) in key.placed) fill(id, version).$1,
        for (final (id, version) in key.resting) fill(id, version).$1,
      };
      final placements = <VelloPlacement>[];
      final retained = keep.toList();
      late var spare = (BigInt.one << 63) - BigInt.one;
      for (final (id, version, scale, angle, dx, dy) in key.placed) {
        void place(BigInt part) => placements.add(
            VelloPlacement(tile: part, page: key.pages.of[id], scale: scale, angle: angle, dx: dx, dy: dy));
        final (native, revision) = fill(id, version);
        place(native);
        final ink = _ink[id]!;
        final parts = ink.refused == null ? null : ink.parts;
        if (lane.sent[native] != revision && !versions.containsKey(native)) {
          changed.add(parts?.first ?? _ink[native]!.tile!);
          versions[native] = revision;
        }
        if (parts == null) continue;
        for (final part in parts.skip(1)) {
          while (keep.contains(spare)) {
            spare -= BigInt.one;
          }
          retained.add(spare);
          place(spare);
          changed.add(VelloInkTile(id: spare, points: part.points, counts: part.counts, runs: part.runs));
          spare -= BigInt.one;
        }
      }
      final generation = ++lane.generation;
      final transport = _transport!;
      final size = (key.width, key.height);
      if (lane.size != size) {
        memory.room(_laneBytes(key.width, key.height) - _heldBy(lane), Kept.shown);
        lane.size = size;
      }
      final submit = !lane.floating && _repairingDrop && _patch != null && _core is RustDirectCore
          ? _core._submit
          : _core.render;
      final frame = await submit(
          target,
          generation,
          changed,
          retained,
          VelloPicture(width: key.width, height: key.height, pages: [
            for (final page in key.pages.rects)
              VelloPage(
                  left: page.left * key.ratio,
                  top: page.top * key.ratio,
                  right: page.right * key.ratio,
                  bottom: page.bottom * key.ratio),
          ], placements: placements));
      if (_closed || lane.target != target || !_working(lane)) return;
      switch (frame.status) {
        case VelloDirectStatus.ready:
          lane.busyReplies = 0;
          lane.fullReplies = 0;
          if (!lane.floating) _recovery._pressureStreak = 0;
          _rememberSent(lane, keep, versions);
          lane.rendered++;
          if (!_current(lane, key)) {
            lane.lateFrames++;
            _core.discard(target, frame.slot, generation);
            return;
          }
          final presentingTurn = _turn;
          await lane.present(transport, frame.slot, key);
          if (lane.target != target || !_working(lane)) return;
          lane.presented(frame.slot, key);
          if (!lane.floating) {
            if (_lastExactTurn > presentingTurn && !key.same(lane.wanted)) {
              lane.lateFrames++;
              await lane.dropUnused(transport);
              if (!_closed && lane.target == target) _frames.changed(FrameReason.texture);
              return;
            }
            _stopWaiting();
            _unseen = true;
            _recovery.presented();
          }
          _frames.changed(FrameReason.texture);
        case VelloDirectStatus.busy:
          _rememberSent(lane, keep, versions);
          if (lane.dropUnused(transport) case final dropped?) {
            await dropped;
            return;
          }
          _recovery.wait(lane);
        case VelloDirectStatus.full when lane.floating:
          _recovery.lost(lane, 'no memory for a second image', counts: false);
        case VelloDirectStatus.full:
          _rememberSent(lane, keep, versions);
          _recovery.wait(lane, full: true);
        case VelloDirectStatus.stale:
        case VelloDirectStatus.lost:
        case VelloDirectStatus.gone:
        case VelloDirectStatus.invalid:
          fail('the GPU renderer refused a frame: ${frame.status.name}');
      }
    } catch (error) {
      fail(error is DirectUnavailable ? error.reason : '$error');
    } finally {
      lane
        ..busy = false
        ..rendering = null;
      _pump(lane);
    }
  }

  void _stopWaiting() {
    _staleSince?.cancel();
    _staleSince = null;
    _tooLate = false;
  }

  void _rememberSent(_Lane lane, Set<BigInt> kept, Map<BigInt, int> versions) {
    lane.sent.removeWhere((id, _) => !kept.contains(id));
    lane.sent.addAll(versions);
  }

  void _report(DirectUnavailable refusal, String library) {
    if (mode == DirectMode.force) FlutterError.reportError(FlutterErrorDetails(exception: refusal, library: library));
  }

  void _shut() {
    _reshapeHome = null;
    if (_reshape != null) {
      _reshape = null;
      _grabWaits = _regrabbed = false;
      _held = false;
      _screen = null;
      _merging = null;
    }
    _floatIdle?.cancel();
    _floatIdle = null;
    _mainSettle?.cancel();
    _mainSettle = null;
    _lastMotionWanted = null;
    _mainTransform = null;
    _stopWaiting();
    _unseen = false;
    _main.release(this);
    _float.release(this);
  }

  Future<void> _close(int target, [InkTextureTransport? transport]) {
    Future<void> release() async {
      try {
        if (transport != null) await transport.close(target);
      } catch (_) {}
      try {
        await _core.close(target);
      } catch (error) {
        _report(error is DirectUnavailable ? error : DirectUnavailable('$error'), 'vello texture close');
      }
    }
    final work = release();
    _pendingCloses.add(work);
    return work.whenComplete(() => _pendingCloses.remove(work));
  }

  Future<void> flushCloses() async {
    while (_pendingOpens.isNotEmpty || _pendingCloses.isNotEmpty) {
      await Future.wait([..._pendingOpens, ..._pendingCloses]);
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
    _closed = true;
    _recovery.dispose();
    memory
      ..gpuShare = 0
      ..leave(this);
    _shut();
    await flushCloses();
  }
}

class _ReshapePainter extends CustomPainter {
  _ReshapePainter(this.pose, this.tiles, {this.angle = 0, this.at});

  final double angle;
  final ui.Offset? at;

  _ReshapePainter? carried(InkPose rested, double angle) {
    final (x, y, xx, xy, yx, yy) = rested;
    final cos = math.cos(angle), sin = math.sin(angle);
    final sx = pose.$3, sy = pose.$6;
    if (!x.isFinite || !y.isFinite ||
        !((xx / sx - cos).abs() < 1e-6 && (yx / sx - sin).abs() < 1e-6 &&
            (xy / sy + sin).abs() < 1e-6 && (yy / sy - cos).abs() < 1e-6)) {
      return null;
    }
    return _ReshapePainter(pose, tiles, angle: angle, at: ui.Offset(x, y));
  }

  final InkPose pose;
  final List<VelloInkTile> tiles;

  static _ReshapePainter? from(_Key target, InkPose pose) {
    final (originX, originY, sx, xy, yx, sy) = target.pose!;
    final (x, y, xx, b, c, yy) = pose;
    if (!target.fits || !x.isFinite || !y.isFinite || !sx.isFinite || !sy.isFinite ||
        sx == 0 || sy == 0 || xy != 0 || yx != 0 || (sx, xy, yx, sy) != (xx, b, c, yy)) {
      return null;
    }
    final tiles = <VelloInkTile>[];
    for (final (i, ink) in target.inks.indexed) {
      final (_, _, scale, angle, dx, dy) = target.placed[i];
      final tile = ink.tile;
      if (scale != target.ratio || angle != 0 || dx != originX * target.ratio ||
          dy != originY * target.ratio || tile == null || ink.glow != null ||
          tile.runs.any((run) => run.tint != null)) {
        return null;
      }
      tiles.add(tile);
    }
    return tiles.isEmpty ? null : _ReshapePainter(pose, tiles);
  }

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    canvas.save();
    canvas.translate(at?.dx ?? pose.$1, at?.dy ?? pose.$2);
    if (angle != 0) canvas.rotate(angle);
    final paint = ui.Paint();
    for (final tile in tiles) {
      for (final run in tile.runs) {
        final path = ui.Path();
        var point = run.outlinePointStart;
        for (var i = run.outlineStart; i < run.outlineStart + run.outlineCount; i++) {
          final end = point + 2 * tile.counts[i];
          if (point < end) {
            path.moveTo(tile.points[point], tile.points[point + 1]);
            for (point += 2; point < end; point += 2) {
              path.lineTo(tile.points[point], tile.points[point + 1]);
            }
            path.close();
          }
        }
        canvas.drawPath(path, paint..color = ui.Color(run.color));
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ReshapePainter oldDelegate) => oldDelegate != this;
}

class _InkClipper extends CustomClipper<ui.Path> {
  const _InkClipper(this.clip);

  final ui.Path clip;

  @override
  ui.Path getClip(ui.Size size) => clip;

  @override
  bool shouldReclip(_InkClipper old) => old.clip != clip;
}

class _OpeningClipper extends CustomClipper<ui.Path> {
  const _OpeningClipper(this.opening);

  final ui.RRect opening;

  @override
  ui.Path getClip(ui.Size size) => ui.Path()
    ..fillType = ui.PathFillType.evenOdd
    ..addRect(ui.Offset.zero & size)
    ..addRRect(opening);

  @override
  bool shouldReclip(_OpeningClipper old) => old.opening != opening;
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
  ChangedInk? changed;
  List<VisibleTile>? _lastCommitted;
  List<VisibleTile>? _lastPieces;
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
      return (_gpuReadbackDraws > 0 || _cpuReadbackDraws > 0 || _misses > 0 || addedInk.isNotEmpty)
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
  bool get textureOutdated => texture?.outdated ?? false;

  @override
  ui.Rect? get keptByTexture => texture?.kept;

  @override
  Matrix4? get pictureMoved => texture?.moved;

  @override
  List<PageGlow> get glow => texture?.glow ?? const [];

  @override
  set glow(List<PageGlow> value) => texture?.glow = value;

  @override
  List<VisibleTile> get addedInk => texture?.added ?? const [];

  @override
  bool get showsFloating => texture?.showsFloating ?? false;

  @override
  InkPose? get draggedPose => texture?.draggedPose;

  @visibleForTesting
  int skippedTiles = 0;

  VelloFloating? _floating;
  int? _view;
  InkPose? _rested;
  InkMark? _mark;
  InkPages _pages = noPages;

  @override
  set floating(VelloFloating? value) {
    _floating = value;
    fallback?.floating = value;
  }

  @override
  void showView(int? revision, {InkPose? rested, InkMark? mark, InkPages pages = noPages}) {
    _view = revision;
    _rested = rested;
    _mark = mark;
    _pages = pages;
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
  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle(),
      VisibleTile? stroke, bool darkStroke = false, bool transformedGrab = false, bool selected = false, BigInt? presentationEpoch}) {
    usedInLastPaint = false;
    _directDraws = 0;
    _gpuReadbackDraws = 0;
    _cpuReadbackDraws = 0;
    _misses = 0;
    if (stroke == null && !identical(visible, _lastCommitted) && visible.isNotEmpty && visible.last.id == VelloTiles.liveId) {
      stroke = visible.last;
      visible = visible.sublist(0, visible.length - 1);
    }
    final live = stroke != null;
    texture?.writing = live;
    texture?.update(visible, ratio,
        floating: _floating, rested: _rested, view: _view, mark: _mark, changed: changed, pages: _pages, style: style,
        selected: selected, presentationEpoch: presentationEpoch,
        transformedGrab: transformedGrab);
    changed = null;
    final same = identical(visible, _lastCommitted);
    _lastCommitted = visible;
    final fallback = this.fallback;
    if (fallback == null) return;
    final pieces = _floating?.pieces ?? const <VisibleTile>[];
    if (!same || !identical(pieces, _lastPieces)) {
      _lastPieces = pieces;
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
    }
    final covers = texture?.covering ?? false;
    _hadDirectCoverage = _hadDirectCoverage || covers;
    if (covers || (!_hadDirectCoverage && (texture?.eligible ?? false))) {
      if (_fallbackActive || live || _fallbackLive) {
        fallback.update(live ? [stroke] : const [], ratio,
            style: darkStroke ? VelloStyle(overlap: style.overlap, darkPaper: {VelloTiles.liveId}) : style);
      }
      _fallbackActive = false;
      _fallbackLive = live;
      return;
    }
    if (live) {
      visible = [...visible, stroke];
      _fallbackContent[stroke.id] = stroke;
      if (darkStroke) style = VelloStyle(overlap: style.overlap, darkPaper: {...style.darkPaper, stroke.id});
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
  void beginScreen() => fallback?.beginScreen();

  @override
  void markScreenImperfect() => fallback?.markScreenImperfect();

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
  int get debugPending {
    final direct = texture;
    final opening = direct != null && (direct._main.opening || direct._recovery.retry != null && !direct._recovery.relieved);
    return super.debugPending + (opening ? 1 : 0);
  }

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
