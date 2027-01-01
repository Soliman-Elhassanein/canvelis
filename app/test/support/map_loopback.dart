import 'dart:io';

class MapLoopback extends HttpOverrides {
  MapLoopback(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client(port, super.createHttpClient(context));
}

class _Client implements HttpClient {
  _Client(this.port, this._relay);
  final int port;
  final HttpClient _relay;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _relay.openUrl(method, url.replace(scheme: 'http', host: '127.0.0.1', port: port));

  @override
  set userAgent(String? value) {}

  @override
  void close({bool force = false}) => _relay.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
