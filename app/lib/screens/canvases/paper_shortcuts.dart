part of '../canvases.dart';

enum _Starter {
  infinite('Infinite', Icons.all_inclusive, paperShortcutInfiniteTint, PaperPattern.dotted),
  blank('Blank page', Icons.insert_drive_file_outlined, paperShortcutBlankTint, PaperPattern.blank),
  lined('Lined paper', Icons.format_list_bulleted, paperShortcutLinedTint, PaperPattern.lined),
  grid('Grid paper', Icons.grid_view_rounded, paperShortcutGridTint, PaperPattern.grid);

  const _Starter(this.title, this.icon, this.tint, this.pattern);
  final String title;
  final IconData icon;
  final Color tint;
  final PaperPattern pattern;

  CanvasSetupDefaults get paper => CanvasSetupDefaults(
    spaceKind: this == infinite ? SpaceKind.infinite : SpaceKind.pages,
    paperPattern: pattern,
  );
}

class _PaperShortcut extends StatefulWidget {
  const _PaperShortcut(this.starter, this.onTap);

  final _Starter starter;
  final VoidCallback? onTap;

  @override
  State<_PaperShortcut> createState() => _PaperShortcutState();
}

class _PaperShortcutState extends State<_PaperShortcut> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final starter = widget.starter;
    final reduced = MediaQuery.disableAnimationsOf(context);
    const ink = paperShortcutInk;
    return LayoutBuilder(builder: (context, box) {
      final narrow = box.maxWidth < 220;
      return MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: _hover && !reduced ? 1 : 0),
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          builder: (context, progress, content) => Transform.translate(
            offset: Offset(0, -3 * progress),
            child: Material(
              color: starter.tint,
              borderRadius: BorderRadius.circular(18),
              clipBehavior: Clip.antiAlias,
              child: KitPress(
                press: widget.onTap,
                hoverColor: Colors.transparent,
                child: Stack(children: [
                  Positioned(
                    right: -7, top: box.maxHeight * .19 - 6 * progress,
                    width: box.maxWidth * (narrow ? .28 : .41), height: box.maxHeight * 1.2,
                    child: Transform.rotate(angle: (13 - 6 * progress) * math.pi / 180,
                      child: DecoratedBox(
                        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(9),
                          boxShadow: const [
                            BoxShadow(color: paperShortcutShadowFar, offset: Offset(-12, 12)),
                            BoxShadow(color: paperShortcutShadowNear, offset: Offset(-6, 6)),
                            BoxShadow(color: paperShortcutShadowDrop, offset: Offset(0, 3), blurRadius: 12),
                          ]),
                        child: ClipRRect(borderRadius: BorderRadius.circular(9),
                          child: CustomPaint(painter: _ShortcutPattern(starter))),
                      )),
                  ),
                  Positioned.fill(child: content!),
                ]),
              ),
            ),
          ),
          child: Padding(
            padding: EdgeInsets.only(left: narrow ? 11 : 21, right: box.maxWidth * (narrow ? .29 : .42)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(starter.icon, size: 22, color: ink),
                SizedBox(height: narrow ? 6 : 12),
                FittedBox(fit: BoxFit.scaleDown, child: Text(starter.title,
                  style: TextStyle(fontSize: narrow ? 14 : 16, color: ink, fontWeight: FontWeight.w600))),
                const SizedBox(height: 3),
                FittedBox(fit: BoxFit.scaleDown, child: Text(starter == _Starter.infinite ? 'Dotted canvas' : 'A4 · Portrait',
                  style: const TextStyle(fontSize: 13, color: paperShortcutSubtitle))),
              ]),
          ),
        ),
      );
    });
  }
}

class _ShortcutPattern extends CustomPainter {
  const _ShortcutPattern(this.starter);
  final _Starter starter;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..strokeWidth = 1;
    switch (starter) {
      case _Starter.blank:
        paint..color = paperShortcutBlankRule..style = PaintingStyle.stroke;
        canvas.drawRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(11), const Radius.circular(4)), paint);
      case _Starter.infinite:
        paint.color = paperShortcutDotRule;
        for (double x = 5; x < size.width; x += 9) {
          for (double y = 5; y < size.height; y += 9) {
            canvas.drawCircle(Offset(x, y), .9, paint);
          }
        }
      case _Starter.lined || _Starter.grid:
        final grid = starter == _Starter.grid;
        paint.color = grid ? paperShortcutGridRule : paperShortcutLinedRule;
        for (double y = 0; y < size.height; y += grid ? 12 : 13) {
          canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
        }
        if (grid) {
          for (double x = 0; x < size.width; x += 12) {
            canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
          }
        } else {
          final x = size.width * .15;
          canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint..color = paperShortcutLinedMargin);
        }
    }
  }

  @override
  bool shouldRepaint(_ShortcutPattern old) => old.starter != starter;
}
