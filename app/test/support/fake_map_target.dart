import 'package:canvelis/ai/service.dart';
import 'package:canvelis/assistant/map_goal.dart';
import 'package:canvelis/assistant/map_request.dart';
import 'package:canvelis/assistant/map_target.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_requests.dart';

class FakeMapTarget implements MapTarget {
  FakeMapTarget(this.label, this.request, this.preview, this.apply);

  @override
  final String label;
  final MapRequest request;
  final String? Function(String) preview;
  final bool Function(String) apply;

  @override
  bool current() => request.current();

  @override
  bool get hasBranch => request.branch != null;

  @override
  List<String>? get headings => request.headings;

  @override
  MapTurn begin(MapGoal goal, String question) => _FakeTurn(this);
}

class _FakeTurn implements MapTurn {
  _FakeTurn(this.target);

  final FakeMapTarget target;
  String? pending;

  @override
  MapRequest get request => MapRequest(target.request.branch, target.current, review: preview);

  @override
  String preview(String changes) {
    pending = changes;
    return target.preview(changes) ?? (throw AiFault.malformed);
  }

  @override
  bool apply() => target.apply(pending!);

  @override
  MapTarget? get followUp => null;

  @override
  MapPreview? get native => null;

  @override
  MapStatus? get refusal => null;

  @override
  void close() => pending = null;
}
