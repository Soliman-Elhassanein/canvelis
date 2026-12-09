import 'dart:io';

import 'package:canvelis/theme/endless_sheet.dart';
import 'package:flutter_test/flutter_test.dart';

// The committed logo files must match the painter. Regenerate them with
// `flutter test tool/brand/generate_brand_assets_test.dart` after changing EndlessSheetPainter.
void main() {
  for (final (path, svg) in [
    ('../brand/logo.svg', EndlessSheetPainter.toSvg()),
    ('../brand/logo-small.svg', EndlessSheetPainter.toSvg(small: true)),
    ('../brand/logo-animated.svg', EndlessSheetPainter.toSvg(animate: true)),
    ('../packaging/linux/icons/hicolor/scalable/apps/canvelis.svg', EndlessSheetPainter.toSvg()),
  ]) {
    test('$path matches EndlessSheetPainter', () {
      expect(File(path).readAsStringSync(), svg);
    });
  }
}
