import 'package:flutter/material.dart';

import '../theme/brand.dart';

Future<T?> showSheetOrDialog<T>({
  required BuildContext context,
  required bool phone,
  required double maxWidth,
  required WidgetBuilder builder,
}) {
  if (phone) {
    return Navigator.of(context).push<T>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (context) => Scaffold(
        backgroundColor: BrandTokens.of(context).surface,
        body: SafeArea(
          child: CustomScrollView(
            slivers: [SliverFillRemaining(hasScrollBody: false, child: builder(context))],
          ),
        ),
      ),
    ));
  }
  return showDialog<T>(
    context: context,
    builder: (context) => Dialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: SingleChildScrollView(child: builder(context)),
      ),
    ),
  );
}
