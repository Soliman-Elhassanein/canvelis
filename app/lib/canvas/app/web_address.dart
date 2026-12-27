final _scheme = RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false);
final _localHost = RegExp(r'^(localhost|[\d.]+)$');

String? webAddress(String typed) {
  final text = typed.trim();
  if (text.isEmpty) return null;
  return _address(text) ?? (_scheme.hasMatch(text) ? null : Uri.https('duckduckgo.com', '/', {'q': text}).toString());
}

String? _address(String text) {
  if (text.contains(RegExp(r'\s'))) return null;
  final complete = _scheme.hasMatch(text);
  var uri = Uri.tryParse(complete ? text : 'https://$text');
  if (uri == null || uri.host.isEmpty || !(uri.isScheme('https') || uri.isScheme('http'))) return null;
  if (!complete) {
    if (uri.userInfo.isNotEmpty) return null;
    if (_localHost.hasMatch(uri.host)) {
      uri = uri.replace(scheme: 'http');
    } else if (!uri.host.contains('.')) {
      return null;
    }
  }
  return uri.replace(userInfo: '').toString();
}

String webSite(String address) {
  final host = Uri.tryParse(address)?.host ?? '';
  return Uri.decodeComponent(host.startsWith('www.') ? host.substring(4) : host);
}

String webOrigin(String address) => switch (Uri.tryParse(address)) {
  final uri? when uri.isScheme('https') || uri.isScheme('http') => uri.origin,
  _ => '',
};

const _embedRefererHosts = {
  'youtube.com',
  'www.youtube.com',
  'youtube-nocookie.com',
  'www.youtube-nocookie.com',
};

const _appReferer = 'https://com.canvelis.canvelis/';

String? webReferer(String address) {
  final uri = Uri.tryParse(address);
  if (uri == null || !uri.isScheme('https') || uri.port != 443 || uri.userInfo.isNotEmpty) return null;
  if (!_embedRefererHosts.contains(uri.host)) return null;
  final normalized = uri.normalizePath();
  if (!normalized.path.startsWith('/embed/')) return null;
  if (normalized.pathSegments.any((segment) => segment == '.' || segment == '..')) return null;
  return _appReferer;
}
