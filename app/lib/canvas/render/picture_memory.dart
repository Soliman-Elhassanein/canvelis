import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;

enum Kept { spare, near, shown }

abstract interface class PictureHolder {
  int get bytes;

  void letGo(Kept rank, int bytes);
}

abstract interface class PictureFile implements PictureHolder {
  int get shownBytes;
}

class PictureMemory {
  PictureMemory({int? limit}) : _limit = limit ?? _limitWithoutCard, _fixed = limit != null;

  static const paperLimit = 8 << 20;
  static const periodLimit = 64 << 10;
  static const paperEntries = 16;

  int paperBudget(PictureHolder holder) => hidden ? 0 : math.min(paperLimit, limit - used + holder.bytes);

  static const _least = 192 << 20;
  static const _most = 1024 << 20;

  static int get _limitWithoutCard =>
      kIsWeb || Platform.isAndroid || Platform.isIOS ? 256 << 20 : 512 << 20;

  final bool _fixed;
  final _holders = <PictureHolder>{};
  int _limit;
  bool _hidden = false;
  bool get hidden => _hidden;
  final _onResume = <PictureHolder, void Function()>{};
  final _onWarning = <PictureHolder, void Function()>{};

  int get _files => _holders.whereType<PictureFile>().fold(0, (sum, holder) => sum + holder.shownBytes);

  int gpuShare = 0;
  int inkNeed = 0;
  int photoNeed = 0;

  int get limit => _limit;

  set cardBudget(int bytes) {
    if (!_fixed) _limit = (bytes * 2).clamp(_least, _most);
  }

  int get _besideGpu => math.max(0, limit - gpuShare);

  int get photoLimit => math.max(0, math.max<int>(limit ~/ 2, _besideGpu - math.min(inkNeed, _besideGpu ~/ 2)) - _files);

  int get inkLimit => math.max(0, _besideGpu - photoNeed - _files);

  int get used => _holders.fold(0, (sum, holder) => sum + holder.bytes);

  void join(PictureHolder holder, {void Function()? onResume, void Function()? onWarning}) {
    _holders.add(holder);
    if (onResume != null) _onResume[holder] = onResume;
    if (onWarning != null) _onWarning[holder] = onWarning;
  }

  void leave(PictureHolder holder) {
    _holders.remove(holder);
    _onResume.remove(holder);
    _onWarning.remove(holder);
  }

  void relieve({required bool hidden}) {
    _hidden = hidden;
    for (final rank in Kept.values) {
      if (!hidden && rank == Kept.shown) break;
      for (final holder in _holders) {
        holder.letGo(rank, holder.bytes);
      }
    }
    for (final warn in _onWarning.values) {
      warn();
    }
  }

  void resume() {
    if (!_hidden) return;
    _hidden = false;
    for (final resume in _onResume.values) {
      resume();
    }
  }

  bool room(int bytes, Kept rank) {
    if (hidden) return false;
    for (final lower in Kept.values.take(rank.index)) {
      for (final holder in _holders) {
        final over = used + bytes - limit;
        if (over <= 0) return true;
        holder.letGo(lower, over);
      }
    }
    return used + bytes <= limit;
  }
}
