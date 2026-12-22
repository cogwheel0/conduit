import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cached_network_image_ce/cached_network_image.dart'
    show BaseCacheManager;
// ignore: implementation_imports
import 'package:cached_network_image_ce/src/cache/default_cache_manager.dart'
    as cached_network_image_ce;
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/server_origin.dart';
import 'package:conduit_core/services/server_tls_http_client_factory.dart';

typedef SelfSignedImageCacheBaseDirectoryProvider =
    Future<Directory> Function();

@visibleForTesting
String? buildSelfSignedImageCacheNamespace(ServerConfig server) {
  final customTls = ServerTlsHttpClientFactory.requiresCustomHttpClient(server);
  if (!customTls && server.customHeaders.isEmpty) {
    return null;
  }

  final uri = ServerTlsHttpClientFactory.parseBaseUri(server.url);
  if (uri == null) {
    return null;
  }

  final tlsMode = !customTls
      ? 'headers'
      : server.hasMutualTlsCredentials
      ? 'mtls'
      : 'selfsigned';
  final host = uri.host.toLowerCase();
  final port = uri.hasPort ? uri.port : 0;
  return 'conduit-$tlsMode-$host:$port';
}

@visibleForTesting
String buildSelfSignedImageCacheDirectoryName(String namespace) {
  final digest = sha256.convert(utf8.encode(namespace)).toString();
  return 'conduit-image-cache-$digest';
}

BaseCacheManager? buildSelfSignedImageCacheManager(
  ServerConfig server, {
  SelfSignedImageCacheBaseDirectoryProvider? cacheDirectoryProvider,
}) {
  final namespace = buildSelfSignedImageCacheNamespace(server);
  if (namespace == null) {
    return null;
  }

  final baseDirectoryProvider = cacheDirectoryProvider ?? getTemporaryDirectory;
  final cacheDirectoryName = buildSelfSignedImageCacheDirectoryName(namespace);

  return cached_network_image_ce.DefaultCacheManager(
    httpClientFactory: () => _SameSiteHeadersClient(
      IOClient(ServerTlsHttpClientFactory.createHttpClient(server)),
    ),
    cacheDirectoryProvider: () async {
      final baseDirectory = await baseDirectoryProvider();
      return Directory(path.join(baseDirectory.path, cacheDirectoryName));
    },
  );
}

/// Follows redirects itself, so that a request's headers stay on the site
/// they are for. `dart:io` drops only `Authorization` and cookies on the way
/// to another site, not the headers a server's own proxy asks for.
class _SameSiteHeadersClient extends http.BaseClient {
  _SameSiteHeadersClient(this._inner);

  static const _maxRedirects = 5;

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    var url = request.url;
    var headers = request.headers;
    var response = await _inner.send(request..followRedirects = false);
    for (var hops = 0; response.isRedirect; hops++) {
      final location = response.headers[HttpHeaders.locationHeader];
      if (location == null) break;
      if (hops == _maxRedirects) {
        throw http.ClientException('Too many redirects', url);
      }
      unawaited(response.stream.listen(null).cancel());
      final next = url.resolve(location);
      if (!imageUrlIsServerOrigin(url.toString(), next.toString())) {
        headers = {
          for (final MapEntry(:key, :value) in headers.entries)
            if (key.toLowerCase() == HttpHeaders.userAgentHeader) key: value,
        };
      }
      url = next;
      response = await _inner.send(
        http.Request(request.method, url)
          ..followRedirects = false
          ..headers.addAll(headers),
      );
    }
    return response;
  }

  @override
  void close() => _inner.close();
}
