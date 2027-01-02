const extensionFileLimit = 4 * 1024 * 1024;

int jsonBytes(Object? value, {int? limit}) {
  var bytes = 0;
  void count(Object? part) {
    if (part is String) {
      bytes += 2;
      for (final rune in part.runes) {
        bytes += switch (rune) {
          8 || 9 || 10 || 12 || 13 || 34 || 92 => 2,
          < 32 || >= 0xd800 && <= 0xdfff => 6,
          < 0x80 => 1,
          < 0x800 => 2,
          < 0x10000 => 3,
          _ => 4,
        };
        if (limit != null && bytes > limit) return;
      }
    } else if (part is Map) {
      bytes += 2 + (part.isEmpty ? 0 : part.length * 2 - 1);
      for (final entry in part.entries) {
        count(entry.key);
        count(entry.value);
        if (limit != null && bytes > limit) return;
      }
    } else if (part is List) {
      bytes += 2 + (part.isEmpty ? 0 : part.length - 1);
      for (final item in part) {
        count(item);
        if (limit != null && bytes > limit) return;
      }
    } else {
      bytes += part.toString().length;
    }
  }

  count(value);
  return bytes;
}
