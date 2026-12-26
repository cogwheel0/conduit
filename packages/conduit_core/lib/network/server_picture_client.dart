import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../models/server_config.dart';
import '../services/server_tls_http_client_factory.dart';
import 'server_origin.dart';

/// Loads pictures and documents, which a server may answer with a redirect
/// to any site: Open WebUI does for a picture whose owner gave an address.
///
/// It follows redirects itself, so what a request carries stays on the
/// origin it was for. `dart:io` drops only `Authorization` and cookies on
/// the way to another one, not the headers a server's own proxy asks for.
/// Once a request left its origin, a redirect back gets none of them either.
/// One that is given up ends at whatever address it is by then.
///
/// https on the same host is another origin, as it is to `dart:io`: another
/// server can be saved there, with its own account and Tailscale routing.
final class ServerPictureClient extends http.BaseClient {
  /// With [server], what is on its origin goes by its certificate settings
  /// and Tailscale routing. Everything else goes as any request of the app's
  /// does, each address of a redirect by its own route.
  ServerPictureClient({ServerConfig? server})
    : _origin = server == null
          ? null
          : ServerTlsHttpClientFactory.parseBaseUri(server.url),
      _own =
          server != null &&
              ServerTlsHttpClientFactory.requiresCustomHttpClient(server)
          ? IOClient(ServerTlsHttpClientFactory.createHttpClient(server))
          : null;

  static const maxRedirects = 5;

  final Uri? _origin;
  final http.Client? _own;
  late final http.Client _any = IOClient(HttpClient());

  http.Client _clientFor(Uri url) {
    final own = _own;
    final origin = _origin;
    return own != null &&
            origin != null &&
            imageUrlIsServerOrigin('$origin', '$url')
        ? own
        : _any;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    request.followRedirects = false;
    var url = request.url;
    var headers = request.headers;
    var response = await _clientFor(url).send(request);
    for (var hops = 0; response.isRedirect; hops++) {
      final location = response.headers[HttpHeaders.locationHeader];
      final target = location == null ? null : Uri.tryParse(location);
      if (target == null) break;
      unawaited(response.stream.listen(null, onError: (_) {}).cancel());
      final next = url.resolveUri(target);
      if (hops == maxRedirects || !next.isScheme('http') && !next.isScheme('https')) {
        throw http.ClientException('Redirect refused', url);
      }
      // Another origin gets none, whatever their names: a server's own
      // headers may have any. A cache's validator goes at every redirect,
      // for its copy may be from another address than this one.
      headers = {
        if (imageUrlIsServerOrigin('$url', '$next'))
          for (final MapEntry(:key, :value) in headers.entries)
            if (key.toLowerCase() != HttpHeaders.ifNoneMatchHeader) key: value,
      };
      url = next;
      response = await _clientFor(url).send(
        http.AbortableRequest(
            request.method,
            url,
            abortTrigger: switch (request) {
              http.Abortable(:final abortTrigger) => abortTrigger,
              _ => null,
            },
          )
          ..followRedirects = false
          ..headers.addAll(headers),
      );
    }
    return response;
  }

  @override
  void close() {
    _own?.close();
    _any.close();
  }
}
