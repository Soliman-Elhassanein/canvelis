import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'buttons.dart';

class KitDialog extends StatelessWidget {
  const KitDialog({super.key, this.title, required Widget this.content, this.actions,
      this.scrollable = false, this.insetPadding, this.constraints, this.shape})
      : child = null, clipBehavior = Clip.none;

  const KitDialog.frame({super.key, required Widget this.child, this.insetPadding, this.constraints, this.shape,
      this.clipBehavior = Clip.none}) : title = null, content = null, actions = null, scrollable = false;

  final Widget? title;
  final Widget? content;
  final List<Widget>? actions;
  final bool scrollable;
  final Widget? child;
  final EdgeInsets? insetPadding;
  final BoxConstraints? constraints;
  final ShapeBorder? shape;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) => child == null
      ? AlertDialog(title: title, content: content, actions: actions, scrollable: scrollable,
          insetPadding: insetPadding, constraints: constraints, shape: shape)
      : Dialog(insetPadding: insetPadding, constraints: constraints, shape: shape, clipBehavior: clipBehavior,
          child: child);
}

Future<bool?> askKit(
  BuildContext context, {
  Key? key,
  required Widget title,
  required Widget content,
  required String yes,
  String no = 'Cancel',
  Key? yesKey,
  Key? noKey,
  Size? size,
  bool scrollable = false,
}) => showDialog<bool>(
  context: context,
  builder: (context) => KitDialog(
    key: key, title: title, content: content, scrollable: scrollable,
    actions: [
      KitAction(no, () => Navigator.of(context).pop(false), key: noKey, size: size),
      KitAction(yes, () => Navigator.of(context).pop(true), key: yesKey, size: size, tone: KitTone.filled),
    ],
  ),
);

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
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: SingleChildScrollView(child: builder(context)),
      ),
    ),
  );
}
