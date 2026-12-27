part of '../canvases.dart';

enum _Starter {
  infinite('Infinite', Icons.all_inclusive, 0xffdfeaff, PaperPattern.dotted),
  blank('Blank page', Icons.insert_drive_file_outlined, 0xfffae9d8, PaperPattern.blank),
  lined('Lined paper', Icons.format_list_bulleted, 0xffe9e4f9, PaperPattern.lined),
  grid('Grid paper', Icons.grid_view_rounded, 0xffdcefe9, PaperPattern.grid);

  const _Starter(this.title, this.icon, this.tint, this.pattern);
  final String title;
  final IconData icon;
  final int tint;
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
    const ink = Color(0xff162c45);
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
              color: Color(starter.tint),
              borderRadius: BorderRadius.circular(18),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: widget.onTap,
                hoverColor: Colors.transparent,
                child: Stack(children: [
                  Positioned(
                    right: -7, top: box.maxHeight * .19 - 6 * progress,
                    width: box.maxWidth * (narrow ? .28 : .41), height: box.maxHeight * 1.2,
                    child: Transform.rotate(angle: (13 - 6 * progress) * math.pi / 180,
                      child: DecoratedBox(
                        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(9),
                          boxShadow: const [
                            BoxShadow(color: Color(0x55ffffff), offset: Offset(-12, 12)),
                            BoxShadow(color: Color(0x91ffffff), offset: Offset(-6, 6)),
                            BoxShadow(color: Color(0x1717334c), offset: Offset(0, 3), blurRadius: 12),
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
                  style: const TextStyle(fontSize: 13, color: Color(0xff435871)))),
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
        paint..color = const Color(0xffe8dfd2)..style = PaintingStyle.stroke;
        canvas.drawRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(11), const Radius.circular(4)), paint);
      case _Starter.infinite:
        paint.color = const Color(0xff96abc4);
        for (double x = 5; x < size.width; x += 9) {
          for (double y = 5; y < size.height; y += 9) {
            canvas.drawCircle(Offset(x, y), .9, paint);
          }
        }
      case _Starter.lined || _Starter.grid:
        final grid = starter == _Starter.grid;
        paint.color = grid ? const Color(0xffb6d6ca) : const Color(0xffc7d3ec);
        for (double y = 0; y < size.height; y += grid ? 12 : 13) {
          canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
        }
        if (grid) {
          for (double x = 0; x < size.width; x += 12) {
            canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
          }
        } else {
          final x = size.width * .15;
          canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint..color = const Color(0xffe9b0ad));
        }
    }
  }

  @override
  bool shouldRepaint(_ShortcutPattern old) => old.starter != starter;
}
