import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;

enum Kept { spare, near, shown }

abstract interface class PictureHolder {
  int get bytes;

  void letGo(Kept rank, int bytes);
}

class PictureMemory {
  PictureMemory({int? limit}) : _limit = limit ?? _limitWithoutCard, _fixed = limit != null;

  static const _least = 192 << 20;
  static const _most = 1024 << 20;

  static int get _limitWithoutCard =>
      kIsWeb || Platform.isAndroid || Platform.isIOS ? 256 << 20 : 512 << 20;

  final bool _fixed;
  final _holders = <PictureHolder>{};
  int _limit;

  int gpuShare = 0;
  int inkNeed = 0;
  int photoNeed = 0;

  int get limit => _limit;

  set cardBudget(int bytes) {
    if (!_fixed) _limit = (bytes * 2).clamp(_least, _most);
  }

  int get _besideGpu => math.max(0, limit - gpuShare);

  int get photoLimit => math.max(limit ~/ 2, _besideGpu - math.min(inkNeed, _besideGpu ~/ 2));

  int get inkLimit => math.max(0, _besideGpu - photoNeed);

  int get used => _holders.fold(0, (sum, holder) => sum + holder.bytes);

  void join(PictureHolder holder) => _holders.add(holder);

  void leave(PictureHolder holder) => _holders.remove(holder);

  bool room(int bytes, Kept rank) {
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
