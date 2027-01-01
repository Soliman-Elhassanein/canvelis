import 'package:flutter/material.dart';

class KitScroll extends StatelessWidget {
  const KitScroll({super.key, required this.controller, this.always = false, required this.child});

  final ScrollController controller;
  final bool always;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Scrollbar(controller: controller, thumbVisibility: always ? true : null, child: child);
}
