import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_draft.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/services/direct_http_client.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

void main() {
  group('Direct authentication', () {
    final cases = jsonDecode(
      File('test/fixtures/direct_authentication.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    Iterable<Map<String, dynamic>> rows(String name) =>
        (cases[name] as List).cast<Map<String, dynamic>>();

    for (final row in rows('editor')) {
      test(row['case'] as String, () {
        final policy = DirectConnectionEditorMode.create(
          source: DirectConnectionEditorSource.values.byName(
            row['source'] as String,
          ),
        ).policy;
        expect([
          for (final mode in DirectAuthenticationMode.values)
            if (policy.allowsAuthentication(
              mode,
              isOpenRouter: row['openRouter'] as bool,
            ))
              mode.name,
        ], row['allowed']);
      });
    }
    for (final row in rows('managedAuth')) {
      test('managed auth ${row['type']}', () {
        final mode = directOpenWebUiAuthentication(row['type'] as String);
        expect(mode.name, row['mode']);
        expect(directOpenWebUiAuthType(mode), row['write']);
      });
    }
    for (final row in rows('keyRequirement')) {
      test(row['case'] as String, () {
        final source = DirectConnectionEditorSource.values.byName(
          row['source'] as String,
        );
        final saved = row['saved'] as String?;
        expect(
          requiresDirectApiKey(
            authentication: DirectAuthenticationMode.values.byName(
              row['mode'] as String,
            ),
            mode: saved == null
                ? DirectConnectionEditorMode.create(source: source)
                : DirectConnectionEditorMode.edit(
                    profileId: 'sample',
                    source: source,
                  ),
            savedAuthentication: saved == null
                ? null
                : DirectAuthenticationMode.values.byName(saved),
            apiKeyDirty: row['dirty'] == true,
            originChanged: row['changed'] == true,
          ),
          row['required'],
        );
      });
    }
    for (final row in rows('review')) {
      test(row['case'] as String, () {
        expect(
          directOriginSecretsReviewed(
            saved: _profile(
              apiKey: 'sample',
              customHeaders: {'X-Example': 'blue'},
            ),
            originChanged: row['changed'] as bool,
            apiKeyDirty: row['keyDirty'] as bool,
          ),
          row['reviewed'],
        );
      });
    }
    for (final row in rows('origin')) {
      test(row['case'] as String, () {
        final saved = _profile(
          apiKey: 'sample',
          customHeaders: {'X-Example': 'blue'},
          mtlsCertificateChainPem: 'sample-chain',
          mtlsPrivateKeyPem: 'sample-key',
          mtlsPrivateKeyPassword: 'sample',
          allowSelfSignedCertificates: true,
        );
        final updated = DirectConnectionProfile.secureUpdate(
          previous: saved,
          next: saved.copyWith(baseUrl: row['next'] as String),
          secretsConfirmedForNewOrigin: row['confirmed'] as bool,
        );
        expect(updated.apiKey != null, row['keepAuth']);
        expect(updated.customHeaders.isNotEmpty, row['keepAuth']);
        expect(updated.allowSelfSignedCertificates, row['keepTls']);
        expect(
          updated.clientCertificate,
          row['keepTls'] == true
              ? DirectClientCertificate.ready
              : DirectClientCertificate.none,
        );
      });
    }
    for (final row in rows('profiles')) {
      test(row['case'] as String, () {
        final profile = _profile(
          baseUrl: row['http'] == true
              ? 'http://example.test'
              : 'https://example.test',
          apiKeyAuthMode: row['apiKeyHeader'] == true
              ? DirectApiKeyAuthMode.apiKeyHeader
              : DirectApiKeyAuthMode.bearer,
          apiKey: row['apiKey'] as String?,
          customHeaders:
              (row['headers'] as Map?)?.cast<String, String>() ?? const {},
          allowSelfSignedCertificates: row['selfSigned'] == true,
          mtlsCertificateChainPem: row['certificate'] as String?,
          mtlsPrivateKeyPem: row['privateKey'] as String?,
          mtlsPrivateKeyPassword: row['password'] as String?,
        );
        expect(profile.credentialIssue?.name, row['issue']);
        expect(profile.validateOrNull() == null, row['issue'] == null);
        expect(profile.clientCertificate.name, row['client'] ?? 'none');
        expect(profile.hasMutualTlsCredentials, row['client'] == 'ready');
        if (row.containsKey('request')) {
          expect(directRequestHeaders(profile), row['request']);
        }
      });
    }
  });

  group('custom header editor', () {
    final cases = jsonDecode(
      File('test/fixtures/direct_custom_headers.json').readAsStringSync(),
    ) as List;
    for (final row in cases.cast<Map<String, dynamic>>()) {
      test(row['case'] as String, () {
        final error = validateDirectCustomHeader(
          (row['existing'] as List).cast<String>(),
          name: row['name'] as String,
          value: row['value'] as String,
          reserved: row['mcp'] == true
              ? DirectMcpServer.reservedHeaderNames
              : DirectConnectionProfile.reservedHeaderNames,
        );
        check(error?.issue.name).equals(row['issue'] as String?);
        check(error?.headerName).equals(row['headerName'] as String?);
      });
    }
  });

  test('OpenRouter identity requires its exact HTTPS API root', () {
    check(isOpenRouterApiBaseUrl(kOpenRouterApiBaseUrl)).isTrue();
    check(isOpenRouterApiBaseUrl('https://eu.openrouter.ai/api/v1/')).isTrue();
    check(isOpenRouterApiBaseUrl('https://openrouter.ai/api/v1/extra'))
        .isFalse();
    check(isOpenRouterApiBaseUrl('http://openrouter.ai/api/v1')).isFalse();
    check(isOpenRouterApiBaseUrl('https://openrouter.example/api/v1'))
        .isFalse();
    check(isOpenRouterApiBaseUrl('https://openrouter.ai.evil.test/api/v1'))
        .isFalse();
    check(isOpenRouterApiBaseUrl('https://user:pass@openrouter.ai/api/v1'))
        .isFalse();
    check(isOpenRouterApiBaseUrl('https://openrouter.ai/api/v1?key=leak'))
        .isFalse();
    check(isOpenRouterApiBaseUrl('https://openrouter.ai/api/v1#fragment'))
        .isFalse();
    check(isOpenRouterApiBaseUrl('https://openrouter.ai:8443/api/v1'))
        .isFalse();
  });

  test('OpenAI platform identity is bound to its HTTPS API hosts', () {
    check(isOpenAiPlatformBaseUrl('https://api.openai.com/v1')).isTrue();
    check(isOpenAiPlatformBaseUrl('https://eu.api.openai.com/v1')).isTrue();
    check(isOpenAiPlatformBaseUrl('http://api.openai.com/v1')).isFalse();
    check(isOpenAiPlatformBaseUrl('https://api.openai.com.evil.test/v1'))
        .isFalse();
    check(isOpenAiPlatformBaseUrl('https://notapi.openai.com/v1')).isFalse();
    check(isOpenAiPlatformBaseUrl('https://example.openai.azure.com/openai'))
        .isFalse();
    check(isOpenAiPlatformBaseUrl('https://api.openai.com:443/v1')).isTrue();
    check(isOpenAiPlatformBaseUrl('https://api.openai.com:8443/v1')).isFalse();
    check(isOpenAiPlatformBaseUrl('https://user:pass@api.openai.com/v1'))
        .isFalse();
    check(isOpenAiPlatformBaseUrl('https://api.openai.com/v1?key=leak'))
        .isFalse();
    check(isOpenAiPlatformBaseUrl('https://api.openai.com/v1#fragment'))
        .isFalse();
  });

  group('DirectConnectionProfile security', () {
    test('versioned document round-trips secrets without redaction loss', () {
      final profile = _profile(
        apiKey: 'secret-key',
        customHeaders: const {'X-Tenant': 'tenant-secret'},
        openAiApiMode: DirectOpenAiApiMode.responses,
        apiKeyAuthMode: DirectApiKeyAuthMode.apiKeyHeader,
        apiVersion: '2024-10-21',
        modelIdPrefix: 'studio',
        tags: const ['local', 'private'],
      );

      final encoded = DirectConnectionProfilesDocument([profile]).encode();
      final decoded = DirectConnectionProfilesDocument.decode(encoded);

      expect(decoded.profiles, hasLength(1));
      expect(decoded.profiles.single.apiKey, 'secret-key');
      expect(
        decoded.profiles.single.openAiApiMode,
        DirectOpenAiApiMode.responses,
      );
      expect(
        decoded.profiles.single.apiKeyAuthMode,
        DirectApiKeyAuthMode.apiKeyHeader,
      );
      expect(decoded.profiles.single.apiVersion, '2024-10-21');
      expect(decoded.profiles.single.modelIdPrefix, 'studio');
      expect(decoded.profiles.single.tags, ['local', 'private']);
      expect(
        decoded.profiles.single.customHeaders['X-Tenant'],
        'tenant-secret',
      );
    });

    test('legacy profiles default to Chat Completions mode', () {
      final profile = DirectConnectionProfile.fromJson({
        'schemaVersion': DirectConnectionProfile.currentSchemaVersion,
        'id': 'legacy-profile',
        'name': 'Legacy provider',
        'adapterKey': kOpenAiCompatibleAdapterKey,
        'baseUrl': 'https://example.test/v1',
      });

      expect(profile.openAiApiMode, DirectOpenAiApiMode.chatCompletions);
    });

    test('rejects unknown persisted protocol and auth modes', () {
      final base = {
        'schemaVersion': DirectConnectionProfile.currentSchemaVersion,
        'id': 'future-profile',
        'name': 'Future provider',
        'adapterKey': kOpenAiCompatibleAdapterKey,
        'baseUrl': 'https://example.test/v1',
      };

      expect(
        () => DirectConnectionProfile.fromJson({
          ...base,
          'openAiApiMode': 'future-protocol',
        }),
        throwsFormatException,
      );
      expect(
        () => DirectConnectionProfile.fromJson({
          ...base,
          'apiKeyAuthMode': 'future-auth',
        }),
        throwsFormatException,
      );
    });

    test('canonicalizes optional API version and model prefix values', () {
      final profile = _profile(
        apiVersion: ' 2024-10-21 ',
        modelIdPrefix: ' studio ',
      );
      final empty = _profile(apiVersion: '  ', modelIdPrefix: '\t');

      expect(profile.apiVersion, '2024-10-21');
      expect(profile.modelIdPrefix, 'studio');
      expect(empty.apiVersion, isNull);
      expect(empty.modelIdPrefix, isNull);
    });

    test('rejects URL credentials, query secrets, and reserved headers', () {
      expect(
        () => _profile(baseUrl: 'https://user:pass@example.test/v1').validate(),
        throwsFormatException,
      );
      expect(
        () => _profile(baseUrl: 'https://example.test/v1?key=x').validate(),
        throwsFormatException,
      );
      expect(
        () =>
            _profile(customHeaders: const {'authorization': 'Basic forged'})
                .validate(),
        throwsFormatException,
      );
      expect(
        () =>
            _profile(customHeaders: const {'X-Test': 'ok\r\nHost: bad'})
                .validate(),
        throwsFormatException,
      );
      expect(
        () => _profile(apiVersion: 'preview?secret=value').validate(),
        throwsFormatException,
      );
      expect(
        () => _profile(modelIdPrefix: 'bad prefix').validate(),
        throwsFormatException,
      );
      expect(
        () => _profile(
          apiKey: 'azure-secret',
          apiKeyAuthMode: DirectApiKeyAuthMode.apiKeyHeader,
          customHeaders: const {'api-key': 'duplicate'},
        ).validate(),
        throwsFormatException,
      );
    });

    test('rejects whitespace around custom header names', () {
      for (final name in [' X-Token', 'X-Token ', '\tX-Token']) {
        expect(
          () => _profile(customHeaders: {name: 'value'}).validate(),
          throwsFormatException,
        );
      }
    });

    test('custom header values match dart:io field-value rules', () {
      for (final value in [
        'before\u0000after',
        'before\u0008after',
        'before\u000bafter',
        'before\u001fafter',
        'before\u007fafter',
        'caf\u00e9',
      ]) {
        expect(
          () => _profile(customHeaders: {'X-Test': value}).validate(),
          throwsFormatException,
        );
      }

      expect(
        _profile(customHeaders: const {'X-Test': 'visible ASCII\twith tab'})
            .validateOrNull(),
        isNull,
      );
    });

    test('blocks plaintext HTTP only when TLS material is configured', () {
      expect(
        () => _profile(
          baseUrl: 'http://localhost:11434',
          mtlsCertificateChainPem: 'CERT',
          mtlsPrivateKeyPem: 'KEY',
        ).validate(),
        throwsFormatException,
      );
    });

    test('allows plaintext HTTP for public, VPN, and private hosts', () {
      for (final baseUrl in const [
        'http://ollama.example.test:11434',
        'http://api.example.test/v1',
        'http://203.0.113.9/v1',
        'http://localhost:11434',
        'http://192.168.1.20:11434',
        'http://100.64.0.20:11434',
        'http://[fd00::20]:11434',
      ]) {
        expect(
          _profile(baseUrl: baseUrl, apiKey: 'secret').validateOrNull(),
          isNull,
          reason: baseUrl,
        );
      }
    });

    test('unconfirmed origin change clears all origin-bound material', () {
      final previous = _profile(
        apiKey: 'old-secret',
        customHeaders: const {'X-Api-Key': 'old-header'},
        allowSelfSignedCertificates: true,
        mtlsCertificateChainPem: 'CERT',
        mtlsPrivateKeyPem: 'KEY',
        mtlsPrivateKeyPassword: 'password',
      );
      final edited = previous.copyWith(baseUrl: 'https://other.test/v1');

      final safe = DirectConnectionProfile.secureUpdate(
        previous: previous,
        next: edited,
      );

      expect(safe.apiKey, isNull);
      expect(safe.customHeaders, isEmpty);
      expect(safe.allowSelfSignedCertificates, isFalse);
      expect(safe.mtlsCertificateChainPem, isNull);
      expect(safe.mtlsPrivateKeyPem, isNull);
      expect(safe.mtlsPrivateKeyPassword, isNull);
    });

    test('same origin retains secrets and exact endpoint prefix', () {
      final previous = _profile(apiKey: 'secret');
      final edited = previous.copyWith(
        baseUrl: 'https://example.test/custom/v1',
      );
      final safe = DirectConnectionProfile.secureUpdate(
        previous: previous,
        next: edited,
      );

      expect(safe.apiKey, 'secret');
      expect(
        safe.requestBaseUri().toString(),
        'https://example.test/custom/v1/',
      );
    });

    test('bearer confirmation never rebinds TLS material', () {
      final previous = _profile(
        apiKey: 'old-secret',
        allowSelfSignedCertificates: true,
        mtlsCertificateChainPem: 'CERT',
        mtlsPrivateKeyPem: 'KEY',
      );
      final edited = previous.copyWith(
        baseUrl: 'https://other.test/v1',
        apiKey: 'new-secret',
      );

      final safe = DirectConnectionProfile.secureUpdate(
        previous: previous,
        next: edited,
        secretsConfirmedForNewOrigin: true,
      );

      expect(safe.apiKey, 'new-secret');
      expect(safe.allowSelfSignedCertificates, isFalse);
      expect(safe.mtlsCertificateChainPem, isNull);
      expect(safe.mtlsPrivateKeyPem, isNull);

      // Nor does a certificate chosen again take a key or a header along.
      final chosen = DirectConnectionProfile.secureUpdate(
        previous: previous,
        next: edited.copyWith(
          mtlsCertificateChainPem: 'NEW CERT',
          mtlsPrivateKeyPem: 'NEW KEY',
        ),
        certificateConfirmedForNewOrigin: true,
      );
      expect(chosen.apiKey, isNull);
      expect(chosen.allowSelfSignedCertificates, isFalse);
      expect(chosen.mtlsCertificateChainPem, 'NEW CERT');
      expect(chosen.mtlsPrivateKeyPem, 'NEW KEY');
    });

    test('explicit confirmation covers the complete bearer/header set', () {
      final previous = _profile(
        apiKey: 'old-secret',
        customHeaders: const {
          'X-Api-Key': 'old-header',
          'X-Tenant': 'tenant-a',
        },
        allowSelfSignedCertificates: true,
        mtlsCertificateChainPem: 'CERT',
        mtlsPrivateKeyPem: 'KEY',
        mtlsPrivateKeyPassword: 'password',
      );
      final edited = previous.copyWith(
        baseUrl: 'https://other.test/v1',
        apiKey: 'new-secret',
        customHeaders: const {
          'X-Api-Key': 'new-header',
          'X-Tenant': 'tenant-a',
        },
      );

      final safe = DirectConnectionProfile.secureUpdate(
        previous: previous,
        next: edited,
        secretsConfirmedForNewOrigin: true,
      );

      expect(safe.apiKey, 'new-secret');
      expect(safe.customHeaders, {
        'X-Api-Key': 'new-header',
        'X-Tenant': 'tenant-a',
      });
      expect(safe.allowSelfSignedCertificates, isFalse);
      expect(safe.mtlsCertificateChainPem, isNull);
      expect(safe.mtlsPrivateKeyPem, isNull);
      expect(safe.mtlsPrivateKeyPassword, isNull);
    });

    test('HTTP factory scopes auth and disables redirects', () {
      final profile = _profile(
        apiKey: 'secret',
        customHeaders: const {'X-Tenant': 'one'},
      );
      final dio = const DirectHttpClientFactory().create(profile);
      addTearDown(() => dio.close(force: true));

      expect(dio.options.baseUrl, 'https://example.test/v1/');
      expect(dio.options.followRedirects, isFalse);
      expect(dio.options.headers['Authorization'], 'Bearer secret');
      expect(dio.options.headers['X-Tenant'], 'one');
    });

    test('HTTP factory supports Azure API-key auth and API versions', () {
      final profile = _profile(
        apiKey: 'azure-secret',
        apiKeyAuthMode: DirectApiKeyAuthMode.apiKeyHeader,
        apiVersion: '2024-10-21',
      );
      final dio = const DirectHttpClientFactory().create(profile);
      addTearDown(() => dio.close(force: true));

      expect(dio.options.headers['api-key'], 'azure-secret');
      expect(dio.options.headers['Authorization'], isNull);
      expect(dio.options.queryParameters['api-version'], '2024-10-21');
    });

    test('HTTP factory rotates cached native TLS clients between profiles', () {
      final dio = Dio();
      addTearDown(() => dio.close(force: true));
      final original = dio.httpClientAdapter;

      const DirectHttpClientFactory().configure(
        dio,
        _profile(allowSelfSignedCertificates: true),
      );
      final customTls = dio.httpClientAdapter as IOHttpClientAdapter;

      expect(customTls, isNot(same(original)));
      expect(customTls.createHttpClient, isNotNull);

      const DirectHttpClientFactory().configure(dio, _profile());
      final defaultTls = dio.httpClientAdapter as IOHttpClientAdapter;

      expect(defaultTls, isNot(same(customTls)));
      expect(defaultTls.createHttpClient, isNull);
    });

    test('HTTP pool reuses only the exact transport security signature', () {
      final pool = DirectHttpClientPool();
      addTearDown(pool.dispose);
      final original = _profile(
        apiKey: 'secret-one',
        customHeaders: const {'X-Tenant': 'one'},
      );

      final first = pool.acquire(original);
      final second = pool.acquire(original);
      expect(second.dio, same(first.dio));

      final edited = _profile(
        apiKey: 'secret-two',
        customHeaders: const {'X-Tenant': 'one'},
      );
      final replacement = pool.acquire(edited);
      expect(replacement.dio, isNot(same(first.dio)));
      expect(
        replacement.dio.options.headers['Authorization'],
        'Bearer secret-two',
      );

      // Retiring a profile never closes its transport out from under an
      // already-authorized in-flight request; release is lease-driven.
      expect(first.dio.httpClientAdapter, isNotNull);
      first.release();
      second.release();
      replacement.release();
    });

    test('HTTP pool invalidation preserves leases and forces a new client', () {
      final adapters = <_CloseRecordingAdapter>[];
      final pool = DirectHttpClientPool(
        dioFactory: (_) {
          final adapter = _CloseRecordingAdapter();
          adapters.add(adapter);
          final dio = Dio();
          dio.httpClientAdapter = adapter;
          return dio;
        },
      );
      addTearDown(pool.dispose);
      final profile = _profile();

      final inFlight = pool.acquire(profile);
      final oldDio = inFlight.dio;
      pool.invalidateProfile(profile.id);

      expect(adapters.single.closed, isFalse);
      final replacement = pool.acquire(profile);
      expect(replacement.dio, isNot(same(oldDio)));
      expect(adapters, hasLength(2));

      inFlight.release();
      expect(adapters.first.closed, isTrue);
      expect(adapters.last.closed, isFalse);
      replacement.release();
    });

    test('HTTP pool bounds idle clients by count and time', () async {
      final adapters = <_CloseRecordingAdapter>[];
      final pool = DirectHttpClientPool(
        dioFactory: (_) {
          final adapter = _CloseRecordingAdapter();
          adapters.add(adapter);
          final dio = Dio();
          dio.httpClientAdapter = adapter;
          return dio;
        },
        maxIdleEntries: 1,
        idleTimeout: const Duration(milliseconds: 20),
      );
      addTearDown(pool.dispose);

      pool.acquire(_profile(id: 'profile-one')).release();
      pool.acquire(_profile(id: 'profile-two')).release();

      expect(adapters, hasLength(2));
      expect(adapters.first.closed, isTrue);
      expect(adapters.last.closed, isFalse);

      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(adapters.last.closed, isTrue);
    });

    test('HTTP pool rejects invalid limits when assertions are disabled', () {
      expect(
        () =>
            DirectHttpClientPool(idleTimeout: const Duration(microseconds: -1)),
        throwsArgumentError,
      );
      expect(() => DirectHttpClientPool(maxIdleEntries: -1), throwsRangeError);
    });

    test('releasing a lease after pool disposal schedules no idle timer', () {
      fakeAsync((async) {
        final pool = DirectHttpClientPool(
          idleTimeout: const Duration(hours: 1),
        );
        final lease = pool.acquire(_profile());

        pool.dispose();
        lease.release();

        expect(async.pendingTimers, isEmpty);
      });
    });
  });
}

DirectConnectionProfile _profile({
  String id = 'profile-one',
  String baseUrl = 'https://example.test/v1',
  String? apiKey,
  Map<String, String> customHeaders = const {},
  bool allowSelfSignedCertificates = false,
  String? mtlsCertificateChainPem,
  String? mtlsPrivateKeyPem,
  String? mtlsPrivateKeyPassword,
  DirectOpenAiApiMode openAiApiMode = DirectOpenAiApiMode.chatCompletions,
  DirectApiKeyAuthMode apiKeyAuthMode = DirectApiKeyAuthMode.bearer,
  String? apiVersion,
  String? modelIdPrefix,
  List<String> tags = const [],
}) => DirectConnectionProfile(
  id: id,
  name: 'Example',
  adapterKey: kOpenAiCompatibleAdapterKey,
  baseUrl: baseUrl,
  openAiApiMode: openAiApiMode,
  apiKeyAuthMode: apiKeyAuthMode,
  apiVersion: apiVersion,
  modelIdPrefix: modelIdPrefix,
  tags: tags,
  apiKey: apiKey,
  customHeaders: customHeaders,
  allowSelfSignedCertificates: allowSelfSignedCertificates,
  mtlsCertificateChainPem: mtlsCertificateChainPem,
  mtlsPrivateKeyPem: mtlsPrivateKeyPem,
  mtlsPrivateKeyPassword: mtlsPrivateKeyPassword,
);

final class _CloseRecordingAdapter implements HttpClientAdapter {
  bool closed = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => throw UnimplementedError();

  @override
  void close({bool force = false}) {
    closed = true;
  }
}
