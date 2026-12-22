import 'dart:io';

/// Every client's connections, noted. None is made, unless [server] is set:
/// then each goes to that local server, whatever host it was for.
final class Dials extends HttpOverrides {
  final List<String> dialed = [];
  HttpServer? server;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          dialed.add(uri.host);
          final to = server;
          return to == null
              ? Future.error(const SocketException('test stops here'))
              : Socket.startConnect(to.address, to.port);
        };
}
