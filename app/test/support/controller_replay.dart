import 'dart:async';

import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/values.dart';
import 'package:fake_async/fake_async.dart';

import 'controller_sequences.dart';
import 'fake_engine.dart';
import 'memory_store.dart';

/// One replayed step: what the controller made the fake engine do next to what the screen did.
typedef ReplayedStep = ({int index, String action, List<String> expected, List<String> actual});

/// Replays every step of [sequence] on one [CanvasController] over a [FakeEngine] and an autosave
/// over a [MemoryStore], in fake time: plain Dart, no Flutter binding. Commands make the controller
/// calls the screen makes for that action; strokes feed the recorded pointer input and edit marks
/// through the controller; waits advance the clock; closing ends the gesture and flushes. After each
/// step pending microtasks and due timers run, as a frame would. The fake answers each call as the
/// real engine did when the sequence was recorded, and autosave lines land in the same log.
List<ReplayedStep> replay(String scenario, Sequence sequence) => fakeAsync((time) {
  final engine = FakeEngine();
  final controller = CanvasController(engine, autosave: NotedAutosave(engine.log.add));
  final screen = _Screen(scenario);
  final replayed = <ReplayedStep>[];
  for (final (index, step) in sequence.steps.indexed) {
    engine.reset(step.calls);
    switch (step.action) {
      case 'stroke':
        _input(controller, step.calls);
      case 'wait':
        time.elapse(Duration(milliseconds: (step.args['ms']! as num).toInt()));
      case 'close':
        controller.finishStroke();
        unawaited(controller.flush());
      default:
        _act(controller, engine, screen, step);
    }
    time.elapse(Duration.zero);
    replayed.add((index: index, action: step.action, expected: step.calls, actual: [...engine.log]));
  }
  return replayed;
});

/// Feeds a recorded stroke's input through the controller: its pointer samples, the edit mark the
/// screen sets for each frame of queued input, and the clipboard read a press makes.
void _input(CanvasController c, List<String> calls) {
  for (final call in calls) {
    final name = call.substring(0, call.indexOf(RegExp(r'[( ]|$')));
    final args = call.contains('(') ? call.substring(call.indexOf('(') + 1, call.indexOf(')')).split(', ') : const <String>[];
    PointerSample sample() => PointerSample(pointer: int.parse(args[0]), x: double.parse(args[1]),
        y: double.parse(args[2]), pressure: double.tryParse(args[3]), timeUs: int.parse(args[4]));
    switch (name) {
      case 'autosave.edited':
        c.edited();
      case 'pointerDown':
        c.pointerDown(sample());
      case 'pointerMove':
        c.pointerMove(sample());
      case 'pointerUp':
        c.pointerUp(int.parse(args[0]), int.parse(args[1]));
      case 'canPaste':
        c.canPaste;
      default:
        throw ArgumentError('no stroke replay for the recorded call "$call"');
    }
  }
}

/// What the screen knows that the controller does not yet: its settings and the page in view.
class _Screen {
  _Screen(String scenario) : pages = scenario == 'pages';

  final bool pages;
  static const pageCount = 3;
  int activePage = 0;
  double smoothing = 0;
  bool prediction = false;
}

/// The arguments the screen passed, read from a recorded call such as `paste(600.0, 400.0)`. They
/// are input (where the pointer was, which color was picked), not decisions.
List<String> _argsOf(List<String> calls, String method) {
  final line = calls.firstWhere((c) => c.startsWith('$method('));
  return line.substring(method.length + 1, line.indexOf(')')).split(', ');
}

CanvasTool? _tool(Object? name) => name == null ? null : CanvasTool.values.byName(name as String);

void _act(CanvasController c, FakeEngine engine, _Screen screen, SequenceStep step) {
  final args = step.args;
  double number(String key) => (args[key]! as num).toDouble();

  // The screen ends any live gesture through its input sink before switching tools or moving the view.
  void endGesture() => engine.finishStroke();

  void switchTool(CanvasTool? tool) {
    endGesture();
    c.activateTool(tool);
    c.applyStrokeFeel(smoothing: screen.smoothing, prediction: screen.prediction, nativeInk: false);
    c.applyPrediction(screen.prediction, nativeInk: false);
  }

  void navigate(bool Function() command) {
    endGesture();
    command();
  }

  switch (step.action) {
    case 'open':
      final pen = args['pen']! as List;
      final highlighter = args['highlighter']! as List;
      screen.smoothing = number('smoothing');
      screen.prediction = args['prediction']! as bool;
      c.start(CanvasSelectMode.values.byName(args['selectMode']! as String));
      c.applyBrushes(
        pen: (color: pen[0] as int, widthPx: (pen[1] as num).toDouble()),
        highlighter: (color: highlighter[0] as int, widthPx: (highlighter[1] as num).toDouble()),
      );
      c.applyStrokeFeel(smoothing: screen.smoothing, prediction: screen.prediction, nativeInk: false);
    case 'switchTool' || 'shortcutTool' || 'setEraserMode':
      switchTool(_tool(args['tool']));
    case 'hand':
      switchTool(null);
    case 'toggleToolControls' || 'openViewMenu':
      break;
    case 'setBrush':
      final pen = _argsOf(step.calls, 'setPenStyle');
      final highlighter = _argsOf(step.calls, 'setHighlighterStyle');
      c.applyBrushes(
        pen: (color: int.parse(pen[0]), widthPx: double.parse(pen[1])),
        highlighter: (color: int.parse(highlighter[0]), widthPx: double.parse(highlighter[1])),
      );
      c.applyPrediction(screen.prediction, nativeInk: false);
    case 'setSelectMode':
      c.setSelectMode(CanvasSelectMode.values.byName(args['mode']! as String));
    case 'escape':
      c.clearSelection();
    case 'copy' || 'copyButton':
      c.copySelection();
    case 'paste':
      if (c.canPaste) {
        final at = _argsOf(step.calls, 'paste');
        c.paste(double.parse(at[0]), double.parse(at[1]));
      }
    case 'duplicate' || 'cloneButton':
      c.cloneSelection();
    case 'nudge':
      c.nudgeSelection(number('dx'), number('dy'));
    case 'resize':
      c.resizeSelection(number('px'));
    case 'cut':
      c.cutSelection();
      // The screen reads the count again to decide whether to announce the cut.
      c.selectionCount;
    case 'delete' || 'deleteButton':
      c.deleteSelection();
    case 'openRestyle':
      if (c.selectionCount > 0) c.beginRestyle();
    case 'restyle':
      final style = _argsOf(step.calls, 'restyleSelection');
      c.restyleSelection(highlighter: style[0] == 'true', color: int.tryParse(style[1]), widthPx: double.tryParse(style[2]));
    case 'undo':
      c.undo();
    case 'redo':
      c.redo();
    case 'home':
      navigate(c.home);
    case 'fitAll':
      navigate(c.fitAll);
    case 'viewBack':
      navigate(c.viewBack);
    case 'zoomStep':
      navigate(() => c.zoomStep(number('factor')));
    case 'fitPage':
      navigate(() => c.fitPage(pages: screen.pages, activePage: screen.activePage));
    case 'fitWidth':
      navigate(() => c.fitWidth(pages: screen.pages, activePage: screen.activePage));
    case 'stepPage':
      final delta = (args['delta']! as num).toInt();
      navigate(() {
        final moved = c.stepPage(delta, pages: screen.pages, activePage: screen.activePage, pageCount: _Screen.pageCount);
        if (moved) screen.activePage = (screen.activePage + delta).clamp(0, _Screen.pageCount - 1);
        return moved;
      });
    case 'minimap':
      endGesture();
      c.beginMinimap(double.parse(_argsOf(step.calls, 'minimapBeginNavigation')[0]));
      final at = _argsOf(step.calls, 'minimapJumpNormalized');
      c.jumpMinimap(double.parse(at[0]), double.parse(at[1]));
      c.endMinimap();
    default:
      throw ArgumentError('no replay for the recorded action "${step.action}"');
  }
}
