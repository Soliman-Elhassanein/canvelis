import '../ai/map_request.dart';

final class MapTarget {
  const MapTarget(this.label, this.request, this.preview, this.apply);

  final String label;
  final MapRequest request;
  final String? Function(String changes) preview;
  final bool Function(String changes) apply;
}
