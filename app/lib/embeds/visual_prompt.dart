import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'embed_bar.dart';
import 'visual_entry.dart';
import 'visual_request.dart';
import 'visual_windows.dart';

class VisualPrompt extends StatelessWidget {
  const VisualPrompt(this.windows, this.draft, {this.scale = 1, super.key});

  final double scale;

  final VisualWindows windows;
  final VisualDraft draft;

  static const _layoutWidth = 360.0;

  static double heightFor(VisualDraft draft, double width) => (draft.height ?? 0) * width / _layoutWidth;

  static Widget below(VisualWindows windows, VisualDraft draft, Rect box, [Rect? area]) {
    final scale = box.width / _layoutWidth;
    return Positioned(
      left: box.left,
      top: box.bottom,
      width: box.width,
      child: TapRegion(
        key: const ValueKey('visual-prompt'),
        groupId: pinnedEmbedGroup,
        child: FittedBox(
          fit: BoxFit.fitWidth,
          child: ConstrainedBox(
            constraints: BoxConstraints.tightFor(
              width: _layoutWidth,
            ).copyWith(maxHeight: area == null ? null : math.max(0, area.bottom - box.bottom) / scale),
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (event) {
                if (event.depth != 0 || windows.prompt != draft) return false;
                final height = event.metrics.extentTotal;
                if (height != draft.height) {
                  draft.height = height;
                  draft.changed();
                }
                return false;
              },
              child: VisualPrompt(windows, draft, scale: scale, key: ObjectKey(draft)),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _settings() async {
    final before = draft.prefs.settings;
    await windows.openAiSettings(draft.client);
    if (windows.prompt == draft) await draft.refresh(saved: draft.prefs.settings != before);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final visual = windows.engine.visual(draft.target);
    if (visual == null) return const SizedBox.shrink();
    if (visual.$1.isEmpty) return VisualEntry(windows, draft, _settings);
    return Material(
      color: t.surface,
      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
      child: SingleChildScrollView(child: VisualEntry(windows, draft, _settings, editing: true, scale: scale)),
    );
  }
}
