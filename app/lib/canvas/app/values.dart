/// The editing tools. The hand is not one: it is no tool, with the selection dropped.
enum CanvasTool { draw, highlight, erasePart, eraseStroke, select }

/// How the Select tool picks: along a drawn outline or inside a dragged box.
enum CanvasSelectMode { lasso, rectangle }

/// One pointer position for the live stroke, in screen pixels.
class PointerSample {
  const PointerSample({required this.pointer, required this.x, required this.y, this.pressure, required this.timeUs});

  final int pointer;
  final double x;
  final double y;

  /// Normalized 0 to 1, or null when the device reports none.
  final double? pressure;
  final int timeUs;
}

/// A brush's color (ARGB) and width in screen pixels.
typedef BrushStyle = ({int color, double widthPx});

/// How a floating image shows: open on screen, minimized to a button, or closed to the image list.
enum FloatingImageState { open, minimized, closed }

/// Where a layer command moves an image among the images it can overlap.
enum ImageLayerStep { up, down, top, bottom }

/// The answer when edits could not be saved before the canvas closes.
enum UnsavedLeaveAction { retry, leave }
