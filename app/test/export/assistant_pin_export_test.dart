import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/export/export_runner.dart' show canvelisCopy;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() => RustLib.init());

  test('editable copy retains filled shapes but only the original saves panel placement', () async {
    core.newCanvas();
    final engine = RustEngine();
    core.FrameOut frame() => engine.frame(1200, 800, 16667);
    frame();
    core.setTool(tool: core.Tool.shape);
    core.setShapeStyle(kind: core.ShapeKind.rectangle, dashed: true, fillOpacity: 50);
    core.pointerDown(id: BigInt.one, x: 200, y: 300, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 350, y: 500, tUs: BigInt.one);
    core.pointerUp(id: BigInt.one, tUs: BigInt.two);
    final id = List.filled(16, 42);
    final shape = await core.saveDocument(canvasId: id);
    expect(shape[4], 22);
    const rect = (400.0, 200.0, 320.0, 420.0);
    final token = frame().assistantRevision!;
    expect(engine.setAssistantPin(token, rect, 320), isTrue);
    expect(engine.clearAssistantPin(token), isFalse);
    final pinned = frame();
    expect(pinned.assistantPin?.rect, rect);
    final saved = await core.saveDocument(canvasId: id);
    final history = core.debugSessionStats().undoLen;
    final copy = await canvelisCopy();
    expect(frame().assistantRevision, pinned.assistantRevision);
    expect(core.debugSessionStats().undoLen, history);
    expect(await core.saveDocument(canvasId: id), orderedEquals(saved));
    core.undo();
    expect(frame().assistantPin, isNull);
    expect(await core.openDocument(bytes: saved), orderedEquals(id));
    expect(frame().assistantPin?.rect, rect);
    expect(await core.openDocument(bytes: copy), isNot(orderedEquals(id)));
    expect(frame().assistantPin, isNull);
    expect(await core.saveDocument(canvasId: id), orderedEquals(shape));
  });
}
