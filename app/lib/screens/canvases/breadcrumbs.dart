import 'package:flutter/material.dart';

import '../../canvas_folder.dart';
import '../../theme/brand.dart';

class CanvasBreadcrumbBar extends StatelessWidget {
  const CanvasBreadcrumbBar({
    super.key,
    required this.breadcrumbs,
    required this.onTapBreadcrumb,
    this.constrainedWidth = true,
  });

  final List<Breadcrumb> breadcrumbs;
  final ValueChanged<String> onTapBreadcrumb;
  final bool constrainedWidth;

  @override
  Widget build(BuildContext context) {
    final list = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          for (var i = 0; i < breadcrumbs.length; i++) ...[
            if (i > 0)
              Icon(Icons.chevron_right, size: 18, color: BrandTokens.of(context).graphite),
            Semantics(
              button: true,
              label: 'Open folder ${breadcrumbs[i].label}',
              child: Tooltip(
                message: 'Open ${breadcrumbs[i].label}',
                child: InkWell(
                  onTap: i == breadcrumbs.length - 1
                      ? null
                      : () => onTapBreadcrumb(breadcrumbs[i].path),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    alignment: Alignment.center,
                    child: Text(
                      breadcrumbs[i].label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: i == breadcrumbs.length - 1
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: BrandTokens.of(context).ink,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );

    return Container(
      width: double.infinity,
      color: BrandTokens.of(context).desk,
      child: constrainedWidth
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 960),
                child: list,
              ),
            )
          : list,
    );
  }
}
