import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

class LibraryPaths {
  static p.Context _context = p.context;

  static p.Context get context => _context;

  @visibleForTesting
  static set context(p.Context value) => _context = value;

  static bool get isWindows => _context.style == p.Style.windows;

  static bool isFullAbsolute(String path) =>
      path.isNotEmpty &&
      !path.contains('\x00') &&
      _context.isAbsolute(path) &&
      !_context.isRootRelative(path);

  static bool isSafeSegment(String segment) =>
      segment.isNotEmpty &&
      segment != '.' &&
      segment != '..' &&
      !segment.startsWith('.') &&
      !segment.contains('\x00') &&
      !(isWindows ? (segment.contains('/') || segment.contains(r'\')) : segment.contains('/'));

  static bool hasParentTraversal(String path) =>
      path.isNotEmpty && _context.split(path).contains('..');

  static String basename(String path) {
    if (path.isEmpty || path.contains('\x00')) return '';
    if (_context.isAbsolute(path) && _context.split(path).length <= 1) return '';
    return _context.basename(path);
  }

  static String? rawParent(String path) {
    if (!isFullAbsolute(path) || _context.split(path).length <= 1) return null;
    return _context.dirname(path);
  }

  static String joinRelative(String base, String relativePath) {
    var result = _context.normalize(base);
    if (relativePath.isEmpty) return result;
    if (_context.isAbsolute(relativePath)) return '';
    final parts = isWindows ? relativePath.split(RegExp(r'[/\\]')) : relativePath.split('/');
    for (final part in parts) {
      if (part.isEmpty) continue;
      if (_context.isAbsolute(part)) return '';
      result = _context.join(result, part);
    }
    return result;
  }

  static bool equals(String a, String b) =>
      isFullAbsolute(a) && isFullAbsolute(b) && _context.equals(a, b);

  static bool isInsideOrSame(String root, String candidate) =>
      isFullAbsolute(root) &&
      isFullAbsolute(candidate) &&
      (_context.equals(root, candidate) || _context.isWithin(root, candidate));

  static List<String>? relativeSegments(String root, String target) {
    if (!isInsideOrSame(root, target)) return null;
    if (_context.equals(root, target)) return const [];
    return _context.split(_context.relative(target, from: root));
  }

  static String relativePathFrom(String root, String target) {
    final segments = relativeSegments(root, target);
    return segments == null || segments.isEmpty ? '' : segments.join('/');
  }
}
