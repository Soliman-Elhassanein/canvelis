import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

enum Kept { spare, near, shown }

abstract interface class PictureHolder {
  int get bytes;

  void letGo(Kept rank, int bytes);
}

class PictureMemory {
  PictureMemory({int? limit}) : limit = limit ?? _limitOfDevice;

  static int get _limitOfDevice => kIsWeb || Platform.isAndroid || Platform.isIOS ? 256 << 20 : 512 << 20;

  final int limit;
  final _holders = <PictureHolder>{};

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
