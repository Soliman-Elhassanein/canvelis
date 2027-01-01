import 'package:flutter/services.dart';

Future<void> loadRichFonts() async {
  await (FontLoader('InstrumentSans')..addFont(rootBundle.load('assets/fonts/InstrumentSans-Regular.ttf'))).load();
  await (FontLoader('packages/mermaid_flutter/Recursive')
        ..addFont(rootBundle.load('packages/mermaid_flutter/fonts/Recursive-Regular.ttf'))
        ..addFont(rootBundle.load('packages/mermaid_flutter/fonts/Recursive-Bold.ttf')))
      .load();
}
