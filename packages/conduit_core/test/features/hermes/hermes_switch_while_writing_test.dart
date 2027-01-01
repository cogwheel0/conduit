import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show hermesChatDrafts;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart'
    show regenerateHistoricalMessageById;
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/cookie_jar_port.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart' show CancelToken, Dio;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/on_fake_time.dart';
import 'support/edit_gateway.dart';

part 'hermes_switch_asked_again_cases.dart';

const _harbour = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _pier = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const _asked = 'When is low tide?';

HermesDesktopTokenSet _tokens(String refresh) => HermesDesktopTokenSet(
  accessToken: 'invented-access',
  refreshToken: refresh,
  expiresAt: DateTime.utc(2100),
);
const _half = 'Low tide ';
const _whole = 'Low tide is at noon.';

/// The Hermes at the harbour, which goes on with its turn whoever listens.
abstract class _Hermes {
  HermesBackendMode get mode;
  HermesBackendService client(HermesConfig config);
  bool get wasStopped;

  /// Whether that client can't reach it.
  bool away = false;

  /// The tokens that client is given in place of its own on its first request.
  HermesDesktopTokenSet? renewed;

  /// The connections such clients were made from.
  final leftClients = <HermesConfig>[];
  void says(String words);
  void ends();

  /// The questions it was asked.
  List<String> get asked;
}

final class _Gateway extends _Hermes {
  _Gateway({required bool authority})
    : gateway = EditGateway(authority: authority) {
    gateway
      ..rest = stored
      ..handler = _answer;
  }

  final EditGateway gateway;
  final stored = StoredTranscript([]);
  @override
  final asked = <String>[];
  /// What its answer to a cut waits for.
  Completer<void>? cutting;
  var _running = false;
  var _said = '';
  int get _nextRow => (stored.transcript.lastOrNull?['id'] as int? ?? 0) + 1;

  void _cut(Object? row) {
    if (row is! int) return;
    stored.transcript = [
      for (final it in stored.transcript)
        if ((it['id']! as int) < row) it,
    ];
  }

  @override
  HermesBackendMode get mode => HermesBackendMode.desktopGateway;

  @override
  HermesBackendService client(HermesConfig config) => HermesDesktopApiService(
    config: config,
    dio: Dio()..httpClientAdapter = stored,
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => gateway.channel,
    ),
    gatewayStartRetryDelays: const [Duration.zero],
  );

  @override
  bool get wasStopped => gateway.methods.any(
    (it) => it == 'session.interrupt' || it == 'prompt.cancel',
  );

  Object? _answer(String method, Map<String, dynamic> params) {
    switch (method) {
      case 'session.create' || 'session.resume':
        return {
          'session_id': 'rt-1',
          'stored_session_id': 'stored-1',
          // A new session has nothing of a turn to tell.
          if (method == 'session.resume') 'running': _running,
          if (gateway.authority) ...{
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
          },
        };
      case 'session.mutate':
        final row = (params['payload'] as Map)['target_message_id'];
        _cut(row);
        if (row == null) break;
        if (cutting case final held?) gateway.holds[method] = held;
      case 'prompt.submit':
        _cut(params['truncate_before_row_id']);
        asked.add('${params['text']}');
        _running = true;
        stored.transcript = [
          ...stored.transcript,
          {'id': _nextRow, 'role': 'user', 'content': params['text']},
        ];
    }
    return null;
  }

  void _tell(String type, Map<String, Object?> payload) => gateway.incoming.add(
    jsonEncode({
      'jsonrpc': '2.0',
      'method': 'event',
      'params': {
        'type': type,
        'session_id': 'rt-1',
        'payload': payload,
        if (gateway.authority) 'admission_id': 'adm-1',
      },
    }),
  );

  @override
  void says(String words) {
    if (_said.isEmpty) _tell('message.start', {});
    _said += words;
    _tell('message.delta', {'text': words});
  }

  @override
  void ends() {
    stored.transcript = [
      ...stored.transcript,
      {'id': _nextRow, 'role': 'assistant', 'content': _said},
    ];
    _running = false;
    _tell('message.complete', {'text': _said});
    _tell('session.info', {'running': false});
  }
}

final class _ApiServer extends _Hermes {
  final _heard = StreamController<HermesRunEvent>.broadcast();
  var _said = '';
  var _running = true;
  final stopped = <String>[];
  @override
  final asked = <String>[];

  /// What the making of a session waits for.
  Completer<void>? making;

  @override
  HermesBackendMode get mode => HermesBackendMode.responsesApi;

  @override
  HermesBackendService client(HermesConfig config) => _ApiClient(config, this);

  @override
  bool get wasStopped => stopped.isNotEmpty;

  @override
  void says(String words) {
    _said += words;
    _heard.add(HermesTokenDelta(words));
  }

  @override
  void ends() => _running = false;

  /// The stream of a response was closed before its end.
  var isCut = false;
}

final class _ApiClient extends HermesApiService {
  _ApiClient(HermesConfig config, this._server)
    : super(config: config, dio: Dio());

  final _ApiServer _server;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async {
    await _server.making?.future;
    return 'stored-1';
  }

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    _server.asked.add(input);
    return 'run-1';
  }

  @override
  Future<HermesResponseStream> streamResponseWithReasoning(
    HermesChatInput input, {
    String? instructions,
    String? sessionId,
    String? conversation,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async {
    _server.asked.add((input as HermesTextChatInput).text);
    // As Hermes does: nobody listens, so it stops.
    unawaited(cancelToken?.whenCancel.then((_) => _server.isCut = true));
    return HermesResponseStream(
      sessionId: 'made-1',
      events: _server._heard.stream,
    );
  }

  @override
  Future<Map<String, dynamic>> getResponse(
    String responseId, {
    CancelToken? cancelToken,
  }) async => {
    'id': responseId,
    'status': _server.isCut ? 'incomplete' : 'in_progress',
    'output': [
      {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'output_text', 'text': _server._said},
        ],
      },
    ],
  };

  @override
  Future<List<Map<String, dynamic>>> getSessionMessages(
    String id, {
    CancelToken? cancelToken,
  }) async {
    await _server.making?.future;
    return [
      for (final (at, words) in _was.indexed)
        {
          'id': 11 + at,
          'role': at.isEven ? 'user' : 'assistant',
          'content': words,
        },
    ];
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => _server._heard.stream;

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async =>
      _server.stopped.add(runId);

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) async => {
    'id': runId,
    'status': _server._running ? 'running' : 'completed',
    if (!_server._running) 'output': _server._said,
  };
}

/// The client that tells [hermes] to stop.
HermesBackendService _leftClient(
  _Hermes hermes,
  HermesConfig config,
  HermesSavedSignIn? signIn,
) {
  hermes.leftClients.add(config);
  if (hermes.away) throw StateError('out of reach');
  final tokens = hermes.renewed;
  if (tokens != null) {
    signIn?.write(HermesDesktopCredentials(nativeTokens: tokens)).ignore();
  }
  return hermes.client(config);
}

/// The other Hermes, which has nothing of the chat.
final class _Other extends HermesApiService {
  _Other(HermesConfig config) : super(config: config, dio: Dio());

  @override
  Future<Map<String, dynamic>> getRun(
    String runId, {
    CancelToken? cancelToken,
  }) => throw StateError('asked after a turn of the other Hermes');
}

final class _OpenDatabase extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

final class _Sync extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Stream<RemapEvent> get remapEvents => const Stream.empty();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

final class _Cookies extends NullCookieJarPort {
  @override
  Future<bool> clearForOrigin(String origin) async => true;
}

final _gatewayModel = hermesDesktopModel(
  modelId: 'tides',
  name: 'Tides',
  provider: 'synthetic-provider',
);

final class _Models extends Models {
  @override
  Future<List<Model>> build() async => [_gatewayModel, hermesSyntheticModel()];
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => _gatewayModel;
}

final class _SelectedAgent extends SelectedModel {
  @override
  Model? build() => hermesSyntheticModel();
}

/// An Open WebUI chat whose question is being answered by the Hermes at the harbour,
/// with another connection saved beside it.
final class _App {
  _App(this.hermes);

  final _Hermes hermes;
  final database = AppDatabase(NativeDatabase.memory());
  final device = AppDatabase(NativeDatabase.memory());
  late final ProviderContainer app;

  HermesConfigController get connections =>
      app.read(hermesConfigProvider.notifier);

  Future<void> switchTo(String connection) async {
    await connections.setActiveConnection(connection);
    await pumpEventQueue();
  }

  static Future<_App> answering(
    _Hermes hermes, {
    bool asResponse = false,
    bool temporary = false,
  }) async {
    final it = _App(hermes);
    await it._start();
    await it._asks(asResponse: asResponse, temporary: temporary);
    return it;
  }

  Future<void> _start() async {
    addTearDown(database.close);
    addTearDown(device.close);
    HermesConnectionProfile profile(String id, String name) =>
        HermesConnectionProfile(
          id: id,
          name: name,
          nameSource: HermesConnectionNameSource.user,
          baseUrl: 'https://${name.toLowerCase()}.example',
          mode: id == _harbour ? hermes.mode : HermesBackendMode.responsesApi,
          documentTrustPrincipalId:
              '${id.substring(0, 8)}-0000-4000-8000-000000000000',
        );
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore({
        PreferenceKeys.hermesEnabled: true,
        PreferenceKeys.hermesConnections: HermesConnectionsDocument(
          connections: [profile(_harbour, 'Harbour'), profile(_pier, 'Pier')],
        ).encode(),
        PreferenceKeys.hermesActiveConnectionId: _harbour,
      }),
    );
    app = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        secureStorageProvider.overrideWithValue(
          InMemorySecureKeyValueStore({
            for (final id in [_harbour, _pier]) ...{
              'hermes_api_key_v1:$id': 'invented-key',
              'hermes_session_key_v1:$id': 'memory',
            },
            'hermes_desktop_credentials_v1:$_harbour': jsonEncode(
              HermesDesktopCredentials(
                legacyToken: 'invented-token',
                nativeTokens: _tokens('first'),
              ).toJson(),
            ),
          }),
        ),
        cookieJarProvider.overrideWithValue(_Cookies()),
        hostHermesConnectionRemovingProvider.overrideWithValue(
          (_) => removal(),
        ),
        leftHermesClientProvider.overrideWithValue(
          (config, signIn) => _leftClient(hermes, config, signIn),
        ),
        directLocalDatabaseProvider.overrideWithValue(device),
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabase.new),
        appDatabaseProvider.overrideWithValue(database),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        modelsProvider.overrideWith(_Models.new),
        selectedModelProvider.overrideWith(
          hermes is _ApiServer ? _SelectedAgent.new : _Selected.new,
        ),
        hermesCapabilitiesProvider.overrideWith(
          (_) async => const HermesCapabilities(),
        ),
        syncEngineProvider.overrideWith(_Sync.new),
        hermesApiServiceProvider.overrideWith((ref) {
          ref
            ..watch(hermesConnectionGenerationProvider)
            ..watch(
              hermesConfigProvider.select(
                (it) => (it.connectionId, it.baseUrl, it.isUsable),
              ),
            );
          final config = ref.read(hermesConfigProvider);
          if (!config.isUsable) return null;
          final client = config.connectionId == _harbour
              ? hermes.client(config)
              : _Other(config);
          ref.onDispose(client.close);
          return client;
        }),
      ],
    );
    addTearDown(app.dispose);
    await connections.waitForSecretsHydration();
    await app.read(modelsProvider.future);
    app
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(hermesOpenTurnsProvider, (_, _) {});
  }

  Future<void> _asks({
    required bool asResponse,
    required bool temporary,
  }) async {
    final chatId = temporary ? newTemporaryChatId(null) : 'chat-1';
    if (!temporary) {
      await database.chatsDao.upsertLocalOnlyChat(
        rows: ChatBlobMapper.blobToRows(
          blob: {
            'title': 'Tides',
            'history': {
              'currentId': 'answer',
              'messages': {
                'question': {
                  'id': 'question',
                  'parentId': null,
                  'childrenIds': ['answer'],
                  'role': 'user',
                  'content': _asked,
                  'timestamp': 1,
                },
                'answer': {
                  'id': 'answer',
                  'parentId': 'question',
                  'childrenIds': <String>[],
                  'role': 'assistant',
                  'content': '',
                  'timestamp': 1,
                },
              },
            },
          },
          chatId: 'chat-1',
          title: 'Tides',
          createdAt: 1,
          updatedAt: 1,
        ),
      );
    }
    final at = DateTime.utc(2026, 12, 31);
    final question = ChatMessage(
      id: 'question',
      role: 'user',
      content: _asked,
      timestamp: at,
      metadata: const {
        'childrenIds': ['answer'],
      },
    );
    final answer = ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: '',
      timestamp: at,
      isStreaming: true,
      metadata: const {
        'transport': kHermesTransport,
        'parentId': 'question',
      },
    );
    final chat = Conversation(
      id: chatId,
      title: 'Tides',
      createdAt: at,
      updatedAt: at,
      messages: [question, answer],
    );
    app.read(activeConversationProvider.notifier).set(
      temporary
          ? chat
          : withChatStorageProvenance(chat, ChatStorageKind.openWebUi),
    );
    app.read(chatMessagesProvider.notifier).setMessages([question, answer]);
    unawaited(
      dispatchHermesRunFromChatForTest(
        app,
        assistantMessageId: answer.id,
        assistantSeed: answer,
        input: _asked,
        existingMessages: const [],
        responseInput: asResponse ? HermesChatInput.text(_asked) : null,
      ),
    );
    await pumpEventQueue();
    if (asResponse) {
      (hermes as _ApiServer)._heard.add(const HermesResponseCreated('resp-1'));
    }
    hermes.says(_half);
    await pumpEventQueue();
  }

  /// What a deletion waits for before its change.
  Future<void> Function() removal = () async {};

  ChatMessage get shown => app.read(chatMessagesProvider).last;

  Future<int> kept() async =>
      (await database.syncMetaDao.openHermesTurns()).length;

  Future<({String content, bool done})> stored() async {
    final row = (await database.messagesDao.getMessage('chat-1', 'answer'))!;
    final payload = jsonDecode(row.payload) as Map<String, dynamic>;
    return (content: row.content, done: payload['done'] == true);
  }
}

/// Another connection is chosen, or the one in use goes, while Hermes writes an answer.
void main() {
  setUp(HermesMixedSessionBindingTrustStore.debugResetRuntimeState);
  tearDown(() {
    HermesMixedSessionBindingTrustStore.debugResetRuntimeState();
    HermesLocalDocumentTrustStore.debugResetRuntimeState();
    PreferencesStore.debugReset();
  });

  for (final (wire, hermes) in <(String, _Hermes Function())>[
    ('a gateway', () => _Gateway(authority: false)),
    ('a session authority', () => _Gateway(authority: true)),
    ('an API server', _ApiServer.new),
  ]) {
    _askedAgainCases(wire, hermes);
    group('over $wire', () {
      fakeTimeTest('the answer goes on there as another connection is chosen', () async {
        final it = await _App.answering(hermes());
        check(it.hermes.wasStopped).isFalse();
        check(await it.kept()).equals(1);
        await it.switchTo(_pier);
        check(it.hermes.wasStopped).isFalse();
        check(await it.kept()).equals(1);
        final half = await it.stored();
        check(half.content.trim()).equals(_half.trim());
        check(half.done).isFalse();
      });

      for (final leaves in [false, true]) {
        for (final early in [false, true]) {
          fakeTimeTest('and is there whole once one comes back, '
              '${early ? 'ended meanwhile' : 'ending then'}, the chat '
              '${leaves ? 'closed' : 'left open'}', () async {
            final it = await _App.answering(hermes());
            if (leaves) it.app.read(activeConversationProvider.notifier).clear();
            await it.switchTo(_pier);
            void goesOn() => it.hermes
              ..says(_whole.substring(_half.length))
              ..ends();
            if (early) goesOn();
            await Future<void>.delayed(const Duration(minutes: 1));
            check((await it.stored()).content.trim()).equals(_half.trim());

            await it.switchTo(_harbour);
            if (!early) {
              await Future<void>.delayed(const Duration(seconds: 20));
              if (!leaves) check(it.shown.isStreaming).isTrue();
              goesOn();
            }
            await Future<void>.delayed(const Duration(minutes: 9));
            check(await it.stored()).equals((content: _whole, done: true));
            check(it.hermes.wasStopped).isFalse();
            if (leaves) return;
            check(it.shown)
              ..has((m) => m.content, 'content').equals(_whole)
              ..has((m) => m.isStreaming, 'isStreaming').isFalse()
              ..has((m) => m.error, 'error').isNull();
          });
        }
      }

      fakeTimeTest('the open chat shows the words so far while the other is in use, '
          'and not that they go on', () async {
        final it = await _App.answering(hermes());
        await it.switchTo(_pier);
        check(it.shown)
          ..has((m) => m.content, 'content').equals(_half)
          ..has((m) => m.isStreaming, 'isStreaming').isFalse();
      });

      for (final (what, goes) in <(String, Future<void> Function(_App it))>[
        ('deleted', (it) => it.connections.deleteConnection(_harbour)),
        if (wire != 'an API server')
          ('signed out of', (it) => it.connections.signOutDesktop()),
        (
          'given another address',
          (it) => it.connections.saveConnection(
            connectionId: _harbour,
            baseUrl: 'https://quay.example',
          ),
        ),
        ('turned off', (it) => it.connections.setEnabled(false)),
      ]) {
        fakeTimeTest('it is stopped as the connection is $what', () async {
          final it = await _App.answering(hermes());
          await goes(it);
          await pumpEventQueue();
          check(it.hermes.wasStopped).isTrue();
          check(it.shown.isStreaming).isFalse();
        });

        fakeTimeTest('come back to with its chat closed, it is stopped as the connection '
            'is $what', () async {
          final it = await _App.answering(hermes());
          it.app.read(activeConversationProvider.notifier).clear();
          await it.switchTo(_pier);
          await it.switchTo(_harbour);
          await Future<void>.delayed(const Duration(seconds: 20));
          check(it.hermes.wasStopped).isFalse();
          await goes(it);
          await pumpEventQueue();
          check(it.hermes.wasStopped).isTrue();
        });

        // Only the connection in use is signed out of.
        if (what == 'signed out of') continue;
        for (final away in [false, true]) {
          fakeTimeTest('left at it, it is ${away ? 'let be' : 'stopped'} once the '
              'connection is $what${away ? ' and out of reach' : ''}', () async {
            final it = await _App.answering(hermes());
            await it.switchTo(_pier);
            it.hermes.away = away;
            await goes(it);
            await pumpEventQueue();
            check(it.hermes.leftClients.single)
              ..has((c) => c.baseUrl, 'baseUrl').equals('https://harbour.example')
              ..has((c) => c.apiKey, 'apiKey').equals('invented-key');
            check(it.hermes.wasStopped).equals(!away);
          });
        }
      }

      fakeTimeTest('left at it in a temporary chat, it is stopped once the connection is '
          'deleted', () async {
        final it = await _App.answering(hermes(), temporary: true);
        await it.switchTo(_pier);
        check(it.hermes.wasStopped).isFalse();
        await it.connections.deleteConnection(_harbour);
        await pumpEventQueue();
        check(it.hermes.wasStopped).isTrue();
      });

      fakeTimeTest('left as the deletion of its connection waits, it is stopped', () async {
        final it = await _App.answering(hermes());
        final removing = Completer<void>();
        it.removal = () => removing.future;
        final deleted = it.connections.deleteConnection(_harbour);
        await it.switchTo(_pier);
        check(it.hermes.wasStopped).isFalse();
        removing.complete();
        await deleted;
        await pumpEventQueue();
        check(it.hermes.wasStopped).isTrue();
      });

      for (final (what, changes) in <(String, Future<void> Function(_App it))>[
        ('a connection', (it) async {}),
        ('one just deleted', (it) => it.connections.deleteConnection(_harbour)),
        (
          'one whose change is still under way',
          (it) async => it.connections
              .saveConnection(
                connectionId: _harbour,
                baseUrl: 'https://quay.example',
              )
              .ignore(),
        ),
      ]) {
        fakeTimeTest('left at $what, nothing of it goes out as all app data is cleared',
            () async {
          final it = await _App.answering(hermes());
          await it.switchTo(_pier);
          await changes(it);
          await it.connections.blockMutationsForAppDataClear();
          await pumpEventQueue();
          check(it.hermes.wasStopped).isFalse();
        });
      }

      fakeTimeTest('left at a connection out of reach that is then deleted, it stays as the words so '
          'far, and nobody waits for more', () async {
        final it = await _App.answering(hermes());
        await it.switchTo(_pier);
        it.hermes.away = true;
        await it.connections.deleteConnection(_harbour);
        await Future<void>.delayed(const Duration(minutes: 1));
        check((await it.stored()).content.trim()).equals(_half.trim());
        check(it.shown)
          ..has((m) => m.content, 'content').equals(_half)
          ..has((m) => m.isStreaming, 'isStreaming').isFalse();

        for (final restarted in [false, true]) {
          it.app.read(activeConversationProvider.notifier).clear();
          if (restarted) it.app.invalidate(hermesOpenTurnsProvider);
          await pumpEventQueue();
          check(because: '$restarted', await it.kept()).equals(restarted ? 0 : 1);
          final again = await it.app
              .read(chatDatabaseRepositoryProvider)
              .loadConversation('chat-1');
          it.app.read(activeConversationProvider.notifier).set(again!.conversation);
          await Future<void>.delayed(const Duration(minutes: 1));
          check(because: '$restarted', it.shown)
            ..has((m) => m.content.trim(), 'content').equals(_half.trim())
            ..has((m) => m.isStreaming, 'isStreaming').isFalse();
        }
      });

      fakeTimeTest('taken up again, it goes on as the other is chosen once more', () async {
        final it = await _App.answering(hermes());
        await it.switchTo(_pier);
        await it.switchTo(_harbour);
        await Future<void>.delayed(const Duration(seconds: 20));
        check(it.shown.isStreaming).isTrue();
        await it.switchTo(_pier);
        await pumpEventQueue();
        check(it.hermes.wasStopped).isFalse();
        check(await it.kept()).equals(1);
        check((await it.stored()).done).isFalse();

        it.hermes
          ..says(_whole.substring(_half.length))
          ..ends();
        await it.switchTo(_harbour);
        await Future<void>.delayed(const Duration(minutes: 9));
        check(await it.stored()).equals((content: _whole, done: true));
      });
    });
  }

  for (final (what, stays, goes) in <(String, bool, Future<void> Function(_App it))>[
    ('Hermes is turned off', true, (it) => it.connections.setEnabled(false)),
    (
      'the connection takes another profile',
      true,
      (it) => it.connections.saveConnection(
        connectionId: _harbour,
        baseUrl: 'https://harbour.example',
        desktopProfile: 'night',
      ),
    ),
    (
      'the connection takes another address',
      false,
      (it) => it.connections.saveConnection(
        connectionId: _harbour,
        baseUrl: 'https://quay.example',
      ),
    ),
  ]) {
    fakeTimeTest('a sign-in that is renewed to stop an answer is '
        '${stays ? 'kept' : 'not kept for another server'} as $what', () async {
      final it = await _App.answering(_Gateway(authority: true));
      await it.switchTo(_pier);
      it.hermes.renewed = _tokens('renewed');
      await goes(it);
      await pumpEventQueue();
      check(it.hermes.wasStopped).isTrue();
      final saved = await it.connections.savedConnectionConfig(_harbour);
      check(saved.desktopCredentials?.nativeTokens?.refreshToken)
          .equals(stays ? 'renewed' : null);
    });
  }

  // Hermes stops a response as its stream is closed, and has no other way to hear it.
  fakeTimeTest('over the Responses of an API server, the answer ends with the words '
      'so far as another connection is chosen', () async {
    final it = await _App.answering(_ApiServer(), asResponse: true);
    await it.switchTo(_pier);
    check((it.hermes as _ApiServer).isCut).isTrue();
    check((await it.stored()).content.trim()).equals(_half.trim());
    check(it.shown.isStreaming).isFalse();

    await it.switchTo(_harbour);
    await Future<void>.delayed(const Duration(minutes: 9));
    check((await it.stored()).content.trim()).equals(_half.trim());
    check((await it.stored()).done).isTrue();
    check(await it.kept()).equals(0);
    check(it.shown.isStreaming).isFalse();
  });
}
