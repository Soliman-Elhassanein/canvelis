import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/ports.dart';
import 'package:canvelis/canvas/render/same_frame.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_engine.dart';
import '../support/render_frames.dart';

class _Store implements CanvasStore {
  int saves = 0;

  @override
  Future<void> save() async {
    saves++;
  }
}

void main() {
  const rect = (20.0, 30.0, 400.0, 500.0);
  final revision = BigInt.from(42);
  test('frame reuse respects placement visibility, projection and revision', () {
    FrameOut frame(AssistantPinOut? pin, {BigInt? token}) =>
        infinite([], assistantRevision: token ?? revision, assistantPin: pin);
    const away = AssistantPinOut(logicalWidth: 400);
    const shown = AssistantPinOut(rect: rect, logicalWidth: 400);
    expect(sameFrame(frame(null), frame(null, token: BigInt.one)), isFalse);
    expect(sameFrame(frame(null), frame(away)), isFalse);
    expect(sameFrame(frame(away), frame(shown)), isFalse);
    expect(sameFrame(frame(shown), frame(null)), isFalse);
    expect(sameFrame(frame(shown), frame(const AssistantPinOut(rect: rect, logicalWidth: 200))), isFalse);
    expect(sameFrame(frame(shown), frame(AssistantPinOut(rect: rect, logicalWidth: 400))), isTrue);
  });

  test('only accepted pin edits dirty the document and none change the tool', () async {
    final engine = FakeEngine();
    final store = _Store();
    final canvas = CanvasController(engine, autosave: Autosave(store));
    final tool = canvas.tool;
    final operations = {
      'setAssistantPin(42, $rect, 400.0)': () => canvas.setAssistantPin(revision, rect, 400),
      'moveAssistantPin(42, $rect, 400.0)': () => canvas.moveAssistantPin(revision, rect, 400),
      'resizeAssistantPin(42, $rect, 400.0)': () => canvas.resizeAssistantPin(revision, rect, 400),
      'clearAssistantPin(42)': () => canvas.clearAssistantPin(revision),
      'revealAssistantPin(42)': () => canvas.revealAssistantPin(revision),
    };
    for (final op in operations.entries) {
      for (final accepted in [false, true]) {
        engine.reset(['${op.key} -> $accepted']);
        expect(op.value(), accepted);
        expect(engine.log, engine.script);
        expect(canvas.tool, tool);
        expect(canvas.unsaved, accepted && !op.key.startsWith('reveal'));
        await canvas.flush();
      }
    }
    expect(store.saves, 4);
  });
}
