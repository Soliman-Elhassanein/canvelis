import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'canvas/adapters/web_blocking.dart';

Stream<LicenseEntry> bundledLicences() async* {
  for (final name in ['Recursive', 'KaTeX', 'Dagre', 'ELK']) {
    yield LicenseEntryWithLineBreaks([name], await rootBundle.loadString('assets/licences/$name.txt'));
  }
  for (final font in ['IBMPlexMono', 'IBMPlexSansArabic', 'InstrumentSans', 'InstrumentSerif']) {
    yield LicenseEntryWithLineBreaks([font], await rootBundle.loadString('assets/fonts/OFL-$font.txt'));
  }
  yield LicenseEntryWithLineBreaks(
    ['Chromium Embedded Framework'],
    await rootBundle.loadString('assets/licences/CEF.txt'),
  );
  yield LicenseEntryWithLineBreaks(['PDFium'], await rootBundle.loadString('assets/licences/PDFium.txt'));
  if (includesBlocking) {
    yield LicenseEntryWithLineBreaks(
      ['EasyList', 'EasyPrivacy', 'Brave Shorts', 'adblock'],
      await rootBundle.loadString('rust/lists/NOTICE'),
    );
    yield LicenseEntryWithLineBreaks(
      ['EasyList', 'EasyPrivacy'],
      await rootBundle.loadString('assets/licences/CC-BY-SA-3.0.txt'),
    );
    yield LicenseEntryWithLineBreaks(['Brave Shorts', 'adblock'], await rootBundle.loadString('rust/lists/MPL-2.0'));
  }
}
