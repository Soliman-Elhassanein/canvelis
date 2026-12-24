import 'package:flutter/foundation.dart';

import 'helper_page.dart';
import 'system_web_page.dart';
import 'web_page.dart';
import 'windows_web_page.dart';

WebPage openWebPage(String address) => switch (defaultTargetPlatform) {
  TargetPlatform.linux => HelperPage(address),
  TargetPlatform.windows => WindowsWebPage(address),
  _ => SystemWebPage(address),
};
