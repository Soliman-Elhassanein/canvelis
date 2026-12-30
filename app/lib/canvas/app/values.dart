enum CanvasTool { draw, highlight, erasePart, eraseStroke, select, shape, text }

enum CanvasSelectMode { lasso, rectangle }

enum PenKind {
  fountain('Fountain'),
  ballpoint('Ballpoint'),
  dashed('Dashed');

  const PenKind(this.label);
  final String label;
}

enum CanvasShape { line, arrow, rectangle, ellipse }

enum SelectionCorner { shape, size }

class PointerSample {
  const PointerSample({required this.pointer, required this.x, required this.y, this.pressure, required this.timeUs});

  final int pointer;
  final double x;
  final double y;

  final double? pressure;
  final int timeUs;
}

typedef BrushStyle = ({int color, double widthPx});

typedef TextContent = ({String text, int color, int? background, double size, double wrap});

enum FloatingImageState { open, minimized, closed }

enum ImageLayerStep { up, down, top, bottom }

enum UnsavedLeaveAction { retry, leave }
