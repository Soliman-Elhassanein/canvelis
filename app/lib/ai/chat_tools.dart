typedef ToolPlan = ({
  String instructions,
  String question,
  Map<String, Object>? schema,
  String Function(Map<String, dynamic>) decode,
  bool correctable,
});

abstract interface class ChatTool {
  bool Function() get current;
  ToolPlan prepare(String question);
}
