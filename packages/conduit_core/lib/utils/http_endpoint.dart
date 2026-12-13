/// The local syntax check for an HTTP endpoint. The server still decides
/// whether the destination is reachable and permitted.
bool isHttpEndpoint(String value) {
  if (value.contains(RegExp(r'[\s\\]'))) return false;
  final uri = Uri.tryParse(value);
  return uri != null &&
      uri.host.isNotEmpty &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      (!uri.hasPort || uri.port > 0 && uri.port <= 65535);
}
