import '../../src/rust/api.dart' as core show SaveStatus;

class CanvasSaveException implements Exception {
  const CanvasSaveException(this.status, [this.message]);

  final core.SaveStatus status;
  final String? message;

  @override
  String toString() =>
      message == null ? 'CanvasSaveException(${status.name})' : 'CanvasSaveException(${status.name}: $message)';
}
