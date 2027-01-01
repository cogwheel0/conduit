import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/network_address.dart';
import 'package:conduit_core/services/user_trusted_certificates.dart';

// Was Flutter's kIsWeb. This file configures a dart:io HttpClient, so on
// web the whole path is inapplicable rather than merely different -- which
// is what the original guard was saying too.
const bool _kIsWeb = bool.fromEnvironment('dart.library.js_util');

/// Builds server-scoped `dart:io` TLS clients for self-signed certs and mTLS.
class ServerTlsHttpClientFactory {
  const ServerTlsHttpClientFactory._();

  /// How long a connection is kept for the next request once the last is over.
  ///
  /// While it waits, dart:io doesn't see the server close it. The next request
  /// goes out on it all the same and is lost, and a message or a file can't be
  /// sent again unasked. Open WebUI's own server closes after five seconds, so
  /// dart:io's fifteen are too many. These are Dio's, for the client that is
  /// replaced here.
  static const Duration _idleTimeout = Duration(seconds: 3);

  /// Parses a server base URL into a usable [Uri].
  static Uri? parseBaseUri(String baseUrl) {
    final trimmed = baseUrl.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    Uri? parsed = Uri.tryParse(trimmed);
    if (parsed == null) {
      return null;
    }

    if (!parsed.hasScheme) {
      parsed =
          Uri.tryParse('https://$trimmed') ?? Uri.tryParse('http://$trimmed');
    }

    return parsed;
  }

  /// Whether the server needs a custom `HttpClient` for TLS.
  static bool requiresCustomHttpClient(ServerConfig serverConfig) =>
      !_kIsWeb && serverConfig.needsCustomTlsClient;

  /// Configures Dio to use the server's TLS settings for all requests, each
  /// routed by [routerFor] when given ([applyTailscaleProxyToHttpClient]).
  static void configureDio(
    Dio dio,
    ServerConfig serverConfig, {
    String? userAgent,
    TailscaleRouter Function()? routerFor,
  }) {
    if (_kIsWeb ||
        (!requiresCustomHttpClient(serverConfig) &&
            userAgent == null &&
            routerFor == null)) {
      return;
    }

    final adapter = dio.httpClientAdapter;
    if (adapter is! IOHttpClientAdapter) {
      return;
    }

    adapter.createHttpClient = () {
      final client = requiresCustomHttpClient(serverConfig)
          ? createHttpClient(serverConfig)
          : (HttpClient()..idleTimeout = _idleTimeout);
      if (routerFor != null) {
        applyTailscaleProxyToHttpClient(
          client,
          routerFor: routerFor,
          explicitOverride: serverConfig.tailscaleRouting,
        );
      }
      if (userAgent != null) {
        client.userAgent = userAgent;
      }
      return client;
    };
  }

  /// Creates a server-scoped [HttpClient] with self-signed, mTLS, and
  /// per-server inbuilt Tailscale routing support.
  static HttpClient createHttpClient(
    ServerConfig serverConfig, {
    SecurityContext? fallbackContext,
  }) {
    final context = _createSecurityContext(serverConfig) ?? fallbackContext;
    final client = HttpClient(context: context)..idleTimeout = _idleTimeout;

    _configureBadCertificateCallback(client, serverConfig);
    applyTailscaleProxyToHttpClient(
      client,
      explicitOverride: serverConfig.tailscaleRouting,
    );
    return client;
  }

  static SecurityContext? _createSecurityContext(ServerConfig serverConfig) {
    if (!serverConfig.hasMutualTlsCredentials) {
      return null;
    }

    final context = SecurityContext(withTrustedRoots: true);
    UserTrustedCertificates.applyTo(context);
    final certificatePem = serverConfig.mtlsCertificateChainPem!.trim();
    final privateKeyPem = serverConfig.mtlsPrivateKeyPem!.trim();
    final password = _normalizePassword(serverConfig.mtlsPrivateKeyPassword);

    try {
      context.useCertificateChainBytes(utf8.encode(certificatePem));
      context.usePrivateKeyBytes(
        utf8.encode(privateKeyPem),
        password: password,
      );
      return context;
    } catch (error) {
      throw StateError(
        'mTLS certificate setup failed. Confirm that the client certificate '
        'and private key are valid PEM files and that the private key '
        'password is correct.',
      );
    }
  }

  static void _configureBadCertificateCallback(
    HttpClient client,
    ServerConfig serverConfig,
  ) {
    if (!serverConfig.allowSelfSignedCertificates) {
      return;
    }

    final baseUri = parseBaseUri(serverConfig.url);
    if (baseUri == null) {
      return;
    }

    final host = networkHost(baseUri.host).toLowerCase();
    final port = baseUri.hasPort ? baseUri.port : null;
    client.badCertificateCallback =
        (X509Certificate _, String requestHost, int requestPort) {
          if (networkHost(requestHost).toLowerCase() != host) {
            return false;
          }
          if (port == null) {
            return true;
          }
          return requestPort == port;
        };
  }

  static String? _normalizePassword(String? value) {
    if (value == null) {
      return null;
    }

    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    return trimmed;
  }
}
