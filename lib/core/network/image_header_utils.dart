import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/network/conduit_user_agent.dart';
import 'package:conduit_core/network/server_origin.dart';

export 'package:conduit_core/network/server_origin.dart'
    show imageUrlIsServerOrigin;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

int _unownedImageCacheKeyNonce = 0;
final String _unownedImageCacheProcessSalt = _newProcessCacheSalt();

String _newProcessCacheSalt() {
  final random = Random.secure();
  return base64UrlEncode(
    List<int>.generate(16, (_) => random.nextInt(256), growable: false),
  );
}

/// Stable, restart-safe owner identity for authenticated image cache keys.
///
/// Derived only from one-way digests of the configured server identity and the
/// session's auth token: two accounts (different tokens) never share cache
/// keys, while the same account produces identical keys across app restarts so
/// the persistent CachedNetworkImage disk cache survives a launch instead of
/// re-downloading every image. No raw secret material enters the key — the
/// token participates exclusively as a truncated-by-hashing sha256 digest.
/// A same-server account transition that reuses the ApiService object still
/// rotates this digest because `updateAuthToken` replaces the token itself.
String _imageCacheOwnerDigest(ApiService api) {
  // The session, not the token: a token renewed for it keeps the key.
  final token = openWebUiSessionKey(api.authToken) ?? '';
  final tokenDigest = token.isEmpty
      ? 'unauthenticated'
      : sha256.convert(utf8.encode(token)).toString();
  final config = api.serverConfig;
  return sha256
      .convert(
        utf8.encode(
          'conduit-image-owner-v1\u0000${config.id}\u0000${config.url}\u0000'
          '$tokenDigest',
        ),
      )
      .toString();
}

/// Builds HTTP headers for protected image requests.
///
/// Includes Authorization (Bearer token or API key), the Conduit User-Agent,
/// and any server-configured custom headers. Returns `null` without an API.
Map<String, String>? buildImageHeadersForUrlFromWidgetRef(
  WidgetRef ref,
  String url,
) {
  try {
    final api = ref.watch(apiServiceProvider);
    if (api == null || !imageUrlIsServerOrigin(api.serverConfig.url, url)) {
      return null;
    }
    final token = ref.watch(authTokenProvider3);
    return _build(api, token);
  } catch (_) {
    // Image authentication is optional enrichment. If the surrounding app
    // owner is unavailable (for example during teardown/bootstrap), fail
    // closed without making an otherwise public image row unbuildable.
    return null;
  }
}

Map<String, String>? readImageHeadersForUrlFromWidgetRef(
  WidgetRef ref,
  String url,
) {
  try {
    final api = ref.read(apiServiceProvider);
    if (api == null || !imageUrlIsServerOrigin(api.serverConfig.url, url)) {
      return null;
    }
    final token = ref.read(authTokenProvider3);
    return _build(api, token);
  } catch (_) {
    return null;
  }
}

/// Returns an opaque cache key for an authenticated server-origin image.
///
/// The default network-image cache keys only by URL. Open WebUI file URLs can
/// be identical across accounts, so URL-only memory/disk entries can expose a
/// previous account's bytes. The key is scoped by a stable owner digest over
/// the server identity and a one-way hash of the session's auth token (plus
/// the digest of the effective request headers), so different accounts never
/// share entries while the same account keeps identical keys across restarts
/// and ApiService rebuilds — the persistent disk cache survives an app launch.
/// Hashing also keeps signed URLs out of cache metadata.
/// Cross-origin/public images retain the package's normal URL key.
///
/// [authSessionEpoch] is retained as an ownership-resolution gate for the
/// calling wrappers (they fail closed to a one-shot key when it is
/// unreadable); it contributes no key material because its identity is random
/// per process, which would otherwise invalidate the disk cache every launch.
String? buildSessionScopedImageCacheKey({
  required ApiService? api,
  required Object authSessionEpoch,
  required String url,
  Map<String, String>? effectiveHeaders,
}) {
  if (api == null) {
    return _buildFailClosedImageCacheKey(url);
  }
  if (!imageUrlIsServerOrigin(api.serverConfig.url, url)) {
    return null;
  }
  final headers = _stableImageHeaderDigest(
    effectiveHeaders,
    managedToken: api.authToken,
  );
  final digest = sha256.convert(
    utf8.encode(
      'conduit-auth-image-v3\u0000$url\u0000'
      '${_imageCacheOwnerDigest(api)}\u0000'
      '$headers',
    ),
  );
  return 'conduit-auth-image-$digest';
}

String? buildImageCacheKeyForUrlFromWidgetRef(
  WidgetRef ref,
  String url, {
  Map<String, String>? effectiveHeaders,
}) {
  try {
    final api = ref.watch(apiServiceProvider);
    if (api == null) {
      return _buildFailClosedImageCacheKey(url);
    }
    if (!imageUrlIsServerOrigin(api.serverConfig.url, url)) {
      if (effectiveHeaders == null || effectiveHeaders.isEmpty) return null;
      return _buildExplicitHeaderImageCacheKey(
        api: api,
        authSessionEpoch: ref.watch(openWebUiAuthSessionEpochProvider),
        url: url,
        effectiveHeaders: effectiveHeaders,
      );
    }
    return buildSessionScopedImageCacheKey(
      api: api,
      authSessionEpoch: ref.watch(openWebUiAuthSessionEpochProvider),
      url: url,
      effectiveHeaders:
          effectiveHeaders ?? _build(api, ref.watch(authTokenProvider3)),
    );
  } catch (_) {
    return _buildFailClosedImageCacheKey(url);
  }
}

String? buildImageCacheKeyForUrlFromContainer(
  ProviderContainer container,
  String url, {
  Map<String, String>? effectiveHeaders,
}) {
  try {
    final api = container.read(apiServiceProvider);
    if (api == null) {
      return _buildFailClosedImageCacheKey(url);
    }
    if (!imageUrlIsServerOrigin(api.serverConfig.url, url)) {
      if (effectiveHeaders == null || effectiveHeaders.isEmpty) return null;
      return _buildExplicitHeaderImageCacheKey(
        api: api,
        authSessionEpoch: container.read(openWebUiAuthSessionEpochProvider),
        url: url,
        effectiveHeaders: effectiveHeaders,
      );
    }
    return buildSessionScopedImageCacheKey(
      api: api,
      authSessionEpoch: container.read(openWebUiAuthSessionEpochProvider),
      url: url,
      effectiveHeaders:
          effectiveHeaders ?? _build(api, container.read(authTokenProvider3)),
    );
  } catch (_) {
    return _buildFailClosedImageCacheKey(url);
  }
}

String _buildExplicitHeaderImageCacheKey({
  required ApiService api,
  required Object authSessionEpoch,
  required String url,
  required Map<String, String> effectiveHeaders,
}) {
  final digest = sha256.convert(
    utf8.encode(
      'conduit-header-image-v2\u0000$url\u0000'
      '${_imageCacheOwnerDigest(api)}\u0000'
      '${_stableImageHeaderDigest(effectiveHeaders)}',
    ),
  );
  return 'conduit-header-image-$digest';
}

/// Returns a deterministic, privacy-safe identity for the exact headers that
/// affect an image response. Header names are case-insensitive and map order is
/// irrelevant; raw bearer, cookie, and tenant values never enter cache keys.
String _stableImageHeaderDigest(
  Map<String, String>? headers, {
  String? managedToken,
}) {
  if (headers == null || headers.isEmpty) {
    return sha256.convert(const <int>[]).toString();
  }
  final entries =
      headers.entries
          .map(
            (entry) => (
              name: entry.key.toLowerCase(),
              value: _sessionHeaderValue(entry.key, entry.value, managedToken),
            ),
          )
          .toList(growable: false)
        ..sort((left, right) {
          final byName = left.name.compareTo(right.name);
          return byName != 0 ? byName : left.value.compareTo(right.value);
        });
  final canonical = StringBuffer();
  for (final entry in entries) {
    canonical
      ..write(entry.name.length)
      ..write(':')
      ..write(entry.name)
      ..write(entry.value.length)
      ..write(':')
      ..write(entry.value);
  }
  return sha256.convert(utf8.encode(canonical.toString())).toString();
}

/// The app's own Open WebUI bearer ([managedToken], the active account's,
/// sent to its own server) as its session ([openWebUiSessionKey]), so a
/// token renewed for that session keeps an image's key. Any other header,
/// another bearer included, is kept exactly: credentials something else
/// supplied are not taken as interchangeable.
String _sessionHeaderValue(String name, String value, String? managedToken) {
  if (managedToken == null ||
      managedToken.isEmpty ||
      name.toLowerCase() != 'authorization' ||
      value != 'Bearer $managedToken') {
    return value;
  }
  return 'Bearer ${openWebUiSessionKey(managedToken) ?? managedToken}';
}

String _buildFailClosedImageCacheKey(String url) {
  // A null cacheKey makes CachedNetworkImage silently fall back to the raw
  // URL. If ownership resolution is unavailable, use a one-shot opaque key so
  // protected bytes can neither read nor populate a URL-shared cache entry.
  // The exceptional path intentionally forgoes cache reuse rather than risking
  // account crossover; a random process salt also prevents persistent disk-key
  // reuse after an app restart. Normal resolution remains stable per
  // account/server owner digest and survives restarts.
  final nonce = _unownedImageCacheKeyNonce++;
  final digest = sha256.convert(
    utf8.encode(
      'conduit-unowned-image-v1\u0000$url\u0000'
      '$_unownedImageCacheProcessSalt\u0000$nonce',
    ),
  );
  return 'conduit-unowned-image-$digest';
}

/// Joins a root-relative image URL, such as the `/api/v1/files/<id>/content`
/// Open WebUI stores for an image a tool returned, to the server's address.
///
/// Any other URL, or one with no usable server address, is returned as is.
String resolveServerRelativeImageUrl(String? serverBaseUrl, String imageUrl) {
  final path = imageUrl.trim();
  if (!path.startsWith('/') || path.startsWith('//')) return imageUrl;
  final base = serverBaseUrl?.trim() ?? '';
  final serverUri = Uri.tryParse(base);
  if (serverUri == null ||
      !_isHttpScheme(serverUri.scheme) ||
      serverUri.host.isEmpty) {
    return imageUrl;
  }
  final root = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
  return '$root$path';
}

/// [resolveServerRelativeImageUrl] against the active server, watched so the
/// image follows a change of server or address.
String resolveServerRelativeImageUrlFromWidgetRef(WidgetRef ref, String url) {
  if (!url.trim().startsWith('/')) return url;
  try {
    return resolveServerRelativeImageUrl(
      ref.watch(apiServiceProvider)?.baseUrl,
      url,
    );
  } catch (_) {
    // As for the headers: with no app owner (teardown or bootstrap), the
    // image fails to load rather than the row failing to build.
    return url;
  }
}

bool _isHttpScheme(String scheme) {
  final lower = scheme.toLowerCase();
  return lower == 'http' || lower == 'https';
}

Map<String, String>? buildImageHeadersForUrlFromContainer(
  ProviderContainer container,
  String url,
) {
  try {
    final api = container.read(apiServiceProvider);
    if (api == null || !imageUrlIsServerOrigin(api.serverConfig.url, url)) {
      return null;
    }
    final token = container.read(authTokenProvider3);
    return _build(api, token);
  } catch (_) {
    return null;
  }
}

Map<String, String> _build(ApiService api, String? token) {
  final headers = <String, String>{};

  if (token != null && token.isNotEmpty) {
    headers['Authorization'] = 'Bearer $token';
  }

  final customHeaders = api.serverConfig.customHeaders;
  if (customHeaders.isNotEmpty) {
    for (final entry in customHeaders.entries) {
      // Persisted legacy configs may predate reserved-header validation.
      // Never let alternate casing replace or supplement the live session's
      // bearer for an authenticated image request.
      final normalizedName = entry.key.toLowerCase();
      if (normalizedName == 'authorization' ||
          (normalizedName == 'cookie' && api.cookieCustomHeaderSuppressed)) {
        continue;
      }
      headers[entry.key] = entry.value;
    }
  }

  return ConduitUserAgent.mergeHeaders(headers);
}
