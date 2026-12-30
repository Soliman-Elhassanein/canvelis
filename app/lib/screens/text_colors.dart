import 'package:flutter/foundation.dart';

mixin TextColors on ChangeNotifier {
  void Function(int? color, {required bool background})? recolorBox;
  int? fontColor;
  int? backgroundColor;
  void chooseTextColor(int? color, {required bool background}) {
    if (background) {
      backgroundColor = color;
    } else {
      fontColor = color;
    }
    recolorBox?.call(color, background: background);
    notifyListeners();
  }
}
