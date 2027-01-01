import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/models/answer_failure.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_client.dart';
import 'package:conduit_core/features/direct_connections/services/ollama_cloud_tools.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';
import 'package:mcp_dart/mcp_dart.dart' as mcp;

void main() {
  test('the + menu lists each server by itself, one that is slow or out of '
      'reach too', () async {
    final fixture = await _McpFixture.start();
    addTearDown(fixture.close);
    var away = true;
    final asked = <String>[];
    Completer<void>? answers;
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        directMcpSessionBuilderProvider.overrideWithValue((servers) async {
          for (final server in servers) {
            asked.add(server.id);
            if (server.id == 'slow') await Completer<void>().future;
            if (server.id == 'gone') await answers?.future;
            if (server.id == 'gone' && away) throw const SocketException('gone');
          }
          return DirectMcpToolSession.open([
            for (final server in servers)
              server.copyWith(endpoint: '${fixture.endpoint}'),
          ]);
        }),
      ],
    );
    addTearDown(container.dispose);

    for (final id in ['here', 'gone', 'slow']) {
      await container
          .read(directMcpServersProvider.notifier)
          .upsert(
            DirectMcpServer(
              id: id,
              name: 'The $id one',
              endpoint: 'https://$id.example/mcp',
            ),
          );
    }

    // No Direct chat has asked for the list yet.
    askDirectMcpServersAgain(container);
    await pumpEventQueue();
    expect(asked, isEmpty);

    Future<List<Tool>> listed(bool Function(Map<String, Tool> tools) test) {
      final found = Completer<List<Tool>>();
      container.listen(directMcpToolsProvider, (_, next) {
        final tools = next.value;
        if (tools == null || found.isCompleted) return;
        if (test({for (final tool in tools) tool.id: tool})) found.complete(tools);
      }, fireImmediately: true);
      return found.future;
    }

    final tools = await listed(
      (tools) =>
          tools['local_mcp:here']!.specs.isNotEmpty &&
          directMcpToolIsAway(tools['local_mcp:gone']!),
    );
    expect(
      [for (final tool in tools) (tool.name, directMcpToolIsAway(tool))],
      [('The here one', false), ('The gone one', true), ('The slow one', false)],
    );

    away = false;
    asked.clear();
    answers = Completer<void>();
    askDirectMcpServersAgain(container);
    await pumpEventQueue();
    // The menu is opened again before it has answered.
    askDirectMcpServersAgain(container);
    await pumpEventQueue();
    answers.complete();
    await listed((tools) => tools['local_mcp:gone']!.specs.isNotEmpty);
    expect(asked, ['gone']);
  });

  for (final (what, away, answer) in <(String, bool, void Function(HttpRequest)?)>[
    ('nobody listens', true, null),
    ('it asks for a sign-in', false, (request) {
      request.response.statusCode = 401;
      unawaited(request.response.close());
    }),
    ('it has a fault', false, (request) {
      request.response.statusCode = 500;
      unawaited(request.response.close());
    }),
  ]) {
    test('a server is called out of reach only where it is: $what', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final endpoint = 'http://127.0.0.1:${server.port}/mcp';
      answer == null ? await server.close(force: true) : server.listen(answer);
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(directMcpServersProvider.notifier)
          .upsert(DirectMcpServer(id: 'one', name: 'One', endpoint: endpoint));
      final told = Completer<Tool>();
      container.listen(directMcpToolsProvider, (_, next) {
        final tool = next.value?.firstOrNull;
        if (tool != null &&
            !told.isCompleted &&
            (directMcpToolIsAway(tool) || directMcpToolIsUnlisted(tool))) {
          told.complete(tool);
        }
      }, fireImmediately: true);
      expect(directMcpToolIsAway(await told.future), away);
    });
  }

  test('lists tools from a Streamable HTTP server', () async {
    final fixture = await _McpFixture.start();
    addTearDown(fixture.close);
    final client = DirectMcpClient(endpoint: fixture.endpoint);
    addTearDown(client.close);

    await client.connect();
    final tools = await client.listTools();

    expect(tools.map((tool) => tool.name), ['echo']);
  });

  test('calls one Streamable HTTP tool', () async {
    final fixture = await _McpFixture.start();
    addTearDown(fixture.close);
    final client = DirectMcpClient(endpoint: fixture.endpoint);
    addTearDown(client.close);

    await client.connect();
    final result = await client.callTool('echo', {'value': 'hello'});

    expect((result.content.single as mcp.TextContent).text, 'hello');
    expect(fixture.callCount, 1);
  });

  test(
    'sends bearer and custom headers only to the configured endpoint',
    () async {
      final fixture = await _McpFixture.start();
      addTearDown(fixture.close);
      final client = DirectMcpClient(
        endpoint: fixture.endpoint,
        headers: const {
          HttpHeaders.authorizationHeader: 'Bearer secret',
          'X-Conduit-Test': 'yes',
        },
      );
      addTearDown(client.close);

      await client.connect();
      await client.listTools();

      expect(fixture.authorizationHeaders, isNotEmpty);
      expect(fixture.authorizationHeaders, everyElement('Bearer secret'));
      expect(fixture.customHeaders, everyElement('yes'));
    },
  );

  test('requires confirmation before LAN HTTP credentials', () async {
    final client = DirectMcpClient(
      endpoint: Uri.parse('http://192.168.1.20/mcp'),
      headers: const {HttpHeaders.authorizationHeader: 'Bearer secret'},
    );
    addTearDown(client.close);

    await expectLater(client.connect(), throwsFormatException);
  });

  test(
    'injects an OAuth token only through the selected server client',
    () async {
      final fixture = await _McpFixture.start();
      addTearDown(fixture.close);
      final server = _oauthServerFor(fixture, accessToken: 'oauth-secret');

      final session = await DirectMcpToolSession.open(
        [server],
        authorizationResolver: (server, {forceRefresh = false}) async =>
            server.oauthTokens!.accessToken,
      );
      addTearDown(session.close);

      expect(fixture.authorizationHeaders, isNotEmpty);
      expect(fixture.authorizationHeaders, everyElement('Bearer oauth-secret'));
    },
  );

  test(
    'refreshes once and retries idempotent MCP preflight after 401',
    () async {
      final fixture = await _McpFixture.start(
        requiredAuthorization: 'Bearer fresh-token',
      );
      addTearDown(fixture.close);
      var forcedRefreshes = 0;

      final session = await DirectMcpToolSession.open(
        [_oauthServerFor(fixture, accessToken: 'stale-token')],
        authorizationResolver: (server, {forceRefresh = false}) async {
          if (forceRefresh) forcedRefreshes++;
          return forceRefresh ? 'fresh-token' : server.oauthTokens!.accessToken;
        },
      );
      addTearDown(session.close);

      expect(session.definitions, hasLength(1));
      expect(forcedRefreshes, 1);
      expect(fixture.authorizationHeaders, contains('Bearer stale-token'));
      expect(fixture.authorizationHeaders, contains('Bearer fresh-token'));
    },
  );

  test('does not replay a tool call after an ambiguous OAuth 401', () async {
    final fixture = await _McpFixture.start(unauthorizedToolCalls: true);
    addTearDown(fixture.close);
    var forcedRefreshes = 0;
    final session = await DirectMcpToolSession.open(
      [_oauthServerFor(fixture, accessToken: 'oauth-secret')],
      authorizationResolver: (server, {forceRefresh = false}) async {
        if (forceRefresh) forcedRefreshes++;
        return 'oauth-secret';
      },
    );
    addTearDown(session.close);

    await expectLater(
      session.execute(session.definitions.single.modelName, const {
        'value': 'once',
      }),
      throwsA(
        isA<DirectProviderException>().having(
          (error) => error.message,
          'message',
          contains('Retry the model turn'),
        ),
      ),
    );

    expect(fixture.callCount, 1);
    expect(forcedRefreshes, 1);
  });

  test('close settles an in-flight tool call', () async {
    final fixture = await _McpFixture.start(holdToolCalls: true);
    addTearDown(fixture.close);
    final client = DirectMcpClient(endpoint: fixture.endpoint);
    addTearDown(client.close);
    await client.connect();

    final call = client.callTool('echo', {'value': 'wait'});
    await fixture.toolCallReceived.future.timeout(const Duration(seconds: 5));
    await client.close().timeout(const Duration(seconds: 5));

    await expectLater(
      call,
      throwsA(anything),
    ).timeout(const Duration(seconds: 5));
  });

  test('normalizes colliding tool names into unique bounded names', () async {
    final fixture = await _McpFixture.start(
      toolNames: ['same.name', 'same name'],
    );
    addTearDown(fixture.close);

    final session = await DirectMcpToolSession.open([
      _serverFor(fixture, id: 'collision-server'),
    ]);
    addTearDown(session.close);

    expect(session.definitions, hasLength(2));
    expect(
      session.definitions.map((tool) => tool.modelName).toSet(),
      hasLength(2),
    );
    for (final definition in session.definitions) {
      expect(definition.modelName, matches(RegExp(r'^[A-Za-z0-9_-]{1,64}$')));
    }
  });

  test('keeps app-only MCP tools out of model definitions', () async {
    final fixture = await _McpFixture.start(
      toolNames: const ['model-tool', 'app-tool'],
      appOnlyToolNames: const {'app-tool'},
    );
    addTearDown(fixture.close);

    final session = await DirectMcpToolSession.open([_serverFor(fixture)]);
    addTearDown(session.close);

    expect(session.definitions.map((tool) => tool.remoteName), ['model-tool']);
  });

  test('sanitizes invalid app metadata during MCP preflight', () async {
    final fixture = await _McpFixture.start(invalidAppMetadata: true);
    addTearDown(fixture.close);

    await expectLater(
      DirectMcpToolSession.open([_serverFor(fixture)]),
      throwsA(
        isA<DirectProviderException>().having(
          (error) => error.message,
          'message',
          'An MCP tool has invalid app metadata.',
        ),
      ),
    );
  });

  test('rejects malformed schemas with a sanitized preflight error', () async {
    final fixture = await _McpFixture.start(invalidSchema: true);
    addTearDown(fixture.close);

    await expectLater(
      DirectMcpToolSession.open([_serverFor(fixture)]),
      throwsA(isA<DirectProviderException>()),
    );
  });

  test('one tool that is too large is its server\'s, not one too many',
      () async {
    final fixture = await _McpFixture.start(
      schemaNoteCharacters: kDirectMcpMaxInputSchemaBytes,
    );
    addTearDown(fixture.close);

    await expectLater(
      DirectMcpToolSession.open([_serverFor(fixture)]),
      throwsA(
        isA<DirectProviderException>()
            .having((e) => e.failure?.code, 'code', AnswerErrorCode.toolServer)
            .having((e) => e.failure?.toolServer, 'server', 'Test server'),
      ),
    );
  });

  test('rejects inventories above the fixed tool limit', () async {
    final fixture = await _McpFixture.start(
      toolNames: List.generate(
        kDirectMcpMaxTools + 1,
        (index) => 'tool_$index',
      ),
    );
    addTearDown(fixture.close);

    await expectLater(
      DirectMcpToolSession.open([_serverFor(fixture)]),
      throwsA(isA<DirectProviderException>()),
    );
  });

  test('rejects a repeated tools/list pagination cursor', () async {
    final fixture = await _McpFixture.start(repeatListCursor: true);
    addTearDown(fixture.close);
    final client = DirectMcpClient(endpoint: fixture.endpoint);
    addTearDown(client.close);
    await client.connect();

    await expectLater(
      client.listTools(),
      throwsA(isA<DirectProviderException>()),
    );
    expect(fixture.listCount, 2);
  });

  test('rejects cumulative paginated inventory overflow', () async {
    final fixture = await _McpFixture.start(
      listPageCount: 9,
      toolDescriptionCharacters: kDirectMcpMaxInventoryBytes ~/ 8,
    );
    addTearDown(fixture.close);
    final client = DirectMcpClient(endpoint: fixture.endpoint);
    addTearDown(client.close);
    await client.connect();

    await expectLater(
      client.listTools(),
      throwsA(isA<DirectProviderException>()),
    );
    expect(fixture.listCount, greaterThan(1));
  });

  test('rejects oversized arguments before tools/call', () async {
    final fixture = await _McpFixture.start();
    addTearDown(fixture.close);
    final session = await DirectMcpToolSession.open([_serverFor(fixture)]);
    addTearDown(session.close);

    await expectLater(
      session.execute(session.definitions.single.modelName, {
        'value': 'x' * (kDirectMcpMaxArgumentsBytes + 1),
      }),
      throwsA(isA<DirectProviderException>()),
    );
    expect(fixture.callCount, 0);
  });

  test('truncates results and omits unsupported binary content', () async {
    final fixture = await _McpFixture.start(
      resultText: 'x' * (kOllamaCloudMaxToolResultCharacters + 100),
      includeImage: true,
    );
    addTearDown(fixture.close);
    final session = await DirectMcpToolSession.open([_serverFor(fixture)]);
    addTearDown(session.close);

    final result = await session.execute(
      session.definitions.single.modelName,
      const {'value': 'hello'},
    );

    expect(result.text.length, kOllamaCloudMaxToolResultCharacters);
    expect(result.text, endsWith('[truncated]'));
    expect(result.text, isNot(contains('aGVsbG8=')));
  });

  test('rejects unknown model-facing tool names', () async {
    final fixture = await _McpFixture.start();
    addTearDown(fixture.close);
    final session = await DirectMcpToolSession.open([_serverFor(fixture)]);
    addTearDown(session.close);

    await expectLater(
      session.execute('unknown', const {}),
      throwsA(isA<DirectProviderException>()),
    );
    expect(fixture.callCount, 0);
  });

  test('closes earlier clients when a later server fails preflight', () async {
    final first = await _McpFixture.start();
    final second = await _McpFixture.start(failDiscovery: true);
    addTearDown(first.close);
    addTearDown(second.close);

    await expectLater(
      DirectMcpToolSession.open([
        _serverFor(first, id: 'first'),
        _serverFor(second, id: 'second'),
      ]),
      throwsA(isA<DirectProviderException>()),
    );
    expect(first.listCount, 1);
    expect(second.discoverCount, 1);
  });
}

DirectMcpServer _serverFor(_McpFixture fixture, {String id = 'test'}) =>
    DirectMcpServer(
      id: id,
      name: 'Test server',
      endpoint: fixture.endpoint.toString(),
    );

DirectMcpServer _oauthServerFor(
  _McpFixture fixture, {
  required String accessToken,
}) => DirectMcpServer(
  id: 'oauth-test',
  name: 'OAuth test server',
  endpoint: fixture.endpoint.toString(),
  authMode: DirectMcpAuthMode.oauth,
  oauthTokens: DirectMcpOAuthTokens(
    accessToken: accessToken,
    refreshToken: 'refresh-secret',
    expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
    authorizationServerIssuer: fixture.endpoint
        .replace(path: '/issuer')
        .toString(),
    resource: fixture.endpoint.toString(),
    clientId: 'public-client',
    tokenEndpoint: fixture.endpoint.replace(path: '/token').toString(),
  ),
);

final class _McpFixture {
  _McpFixture._(
    this.server,
    this.subscription, {
    required this.holdToolCalls,
    required this.toolNames,
    required this.invalidSchema,
    required this.schemaNoteCharacters,
    required this.resultText,
    required this.includeImage,
    required this.failDiscovery,
    required this.repeatListCursor,
    required this.listPageCount,
    required this.toolDescriptionCharacters,
    required this.requiredAuthorization,
    required this.unauthorizedToolCalls,
    required this.appOnlyToolNames,
    required this.invalidAppMetadata,
  });

  final HttpServer server;
  final StreamSubscription<HttpRequest> subscription;
  final bool holdToolCalls;
  final List<String> toolNames;
  final bool invalidSchema;
  final int schemaNoteCharacters;
  final String resultText;
  final bool includeImage;
  final bool failDiscovery;
  final bool repeatListCursor;
  final int listPageCount;
  final int toolDescriptionCharacters;
  final String? requiredAuthorization;
  final bool unauthorizedToolCalls;
  final Set<String> appOnlyToolNames;
  final bool invalidAppMetadata;
  final Completer<void> toolCallReceived = Completer<void>();
  final List<String?> authorizationHeaders = [];
  final List<String?> customHeaders = [];
  int callCount = 0;
  int listCount = 0;
  int discoverCount = 0;

  Uri get endpoint =>
      Uri.parse('http://${server.address.address}:${server.port}/mcp');

  static Future<_McpFixture> start({
    bool holdToolCalls = false,
    List<String> toolNames = const ['echo'],
    bool invalidSchema = false,
    int schemaNoteCharacters = 0,
    String resultText = '',
    bool includeImage = false,
    bool failDiscovery = false,
    bool repeatListCursor = false,
    int listPageCount = 1,
    int toolDescriptionCharacters = 0,
    String? requiredAuthorization,
    bool unauthorizedToolCalls = false,
    Set<String> appOnlyToolNames = const {},
    bool invalidAppMetadata = false,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    late _McpFixture fixture;
    final subscription = server.listen((request) => fixture._handle(request));
    fixture = _McpFixture._(
      server,
      subscription,
      holdToolCalls: holdToolCalls,
      toolNames: toolNames,
      invalidSchema: invalidSchema,
      schemaNoteCharacters: schemaNoteCharacters,
      resultText: resultText,
      includeImage: includeImage,
      failDiscovery: failDiscovery,
      repeatListCursor: repeatListCursor,
      listPageCount: listPageCount,
      toolDescriptionCharacters: toolDescriptionCharacters,
      requiredAuthorization: requiredAuthorization,
      unauthorizedToolCalls: unauthorizedToolCalls,
      appOnlyToolNames: appOnlyToolNames,
      invalidAppMetadata: invalidAppMetadata,
    );
    return fixture;
  }

  Future<void> _handle(HttpRequest request) async {
    authorizationHeaders.add(
      request.headers.value(HttpHeaders.authorizationHeader),
    );
    customHeaders.add(request.headers.value('X-Conduit-Test'));
    if (requiredAuthorization != null &&
        request.headers.value(HttpHeaders.authorizationHeader) !=
            requiredAuthorization) {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.unauthorized;
      await request.response.close();
      return;
    }
    if (request.method != 'POST' || request.uri.path != '/mcp') {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }

    final body =
        jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
    final id = body['id'] as int;
    final method = body['method'] as String;
    Map<String, dynamic> result;
    switch (method) {
      case mcp.Method.serverDiscover:
        discoverCount++;
        if (failDiscovery) {
          request.response.statusCode = HttpStatus.internalServerError;
          await request.response.close();
          return;
        }
        result = const mcp.DiscoverResult(
          supportedVersions: [mcp.stableProtocolVersion],
          capabilities: mcp.ServerCapabilities(
            tools: mcp.ServerCapabilitiesTools(listChanged: false),
          ),
          serverInfo: mcp.Implementation(
            name: 'conduit-test-server',
            version: '1.0.0',
          ),
          ttlMs: 0,
          cacheScope: mcp.CacheScope.private,
        ).toJson();
      case mcp.Method.toolsList:
        listCount++;
        final params = body['params'] as Map<String, dynamic>?;
        final cursor = params?['cursor'] as String?;
        final page = cursor?.startsWith('page-') == true
            ? int.parse(cursor!.substring('page-'.length))
            : 0;
        result = {
          'tools': [
            for (final name in toolNames)
              {
                'name': name,
                'description': toolDescriptionCharacters == 0
                    ? 'Returns its value.'
                    : 'x' * toolDescriptionCharacters,
                'inputSchema': invalidSchema
                    ? {'type': 'string'}
                    : {
                        'type': 'object',
                        'properties': {
                          'value': {
                            'type': 'string',
                            'description': 'x' * schemaNoteCharacters,
                          },
                        },
                      },
                if (invalidAppMetadata || appOnlyToolNames.contains(name))
                  '_meta': invalidAppMetadata
                      ? {'ui': 'invalid'}
                      : {
                          'ui': {
                            'visibility': ['app'],
                          },
                        },
              },
          ],
          if (repeatListCursor)
            'nextCursor': 'repeat'
          else if (page + 1 < listPageCount)
            'nextCursor': 'page-${page + 1}',
          'ttlMs': 0,
          'cacheScope': mcp.CacheScope.private,
        };
      case mcp.Method.toolsCall:
        callCount++;
        if (unauthorizedToolCalls) {
          request.response.statusCode = HttpStatus.unauthorized;
          await request.response.close();
          return;
        }
        if (!toolCallReceived.isCompleted) toolCallReceived.complete();
        if (holdToolCalls) return;
        final params = body['params'] as Map<String, dynamic>;
        final arguments = params['arguments'] as Map<String, dynamic>;
        result = {
          'content': [
            {
              'type': 'text',
              'text': resultText.isEmpty
                  ? arguments['value'] as String
                  : resultText,
            },
            if (includeImage)
              {'type': 'image', 'mimeType': 'image/png', 'data': 'aGVsbG8='},
          ],
          'isError': false,
        };
      default:
        request.response
          ..statusCode = HttpStatus.badRequest
          ..write('unsupported');
        await request.response.close();
        return;
    }

    result.putIfAbsent('resultType', () => mcp.resultTypeComplete);
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(mcp.JsonRpcResponse(id: id, result: result).toJson()));
    await request.response.close();
  }

  Future<void> close() async {
    await subscription.cancel();
    await server.close(force: true);
  }
}
