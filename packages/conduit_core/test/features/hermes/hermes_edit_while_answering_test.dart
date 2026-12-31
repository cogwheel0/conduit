import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart'
    show regenerateHistoricalMessageById;
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:dio/dio.dart'
    show CancelToken, DioException, RequestOptions, Response;
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/edit_gateway.dart';

/// Hermes's gateway as it is while a turn runs: it takes no cut then, and one that is
/// stopped runs until [unwinds], which stores what was said of it.
class _Hermes {
  _Hermes({required bool authority})
    : gateway = EditGateway(authority: authority),
      stored = StoredTranscript([
        {'id': 11, 'role': 'user', 'content': 'Snacks?'},
        {'id': 12, 'role': 'assistant', 'content': 'Rolls.'},
        {'id': 13, 'role': 'user', 'content': 'Drinks?'},
        {'id': 14, 'role': 'assistant', 'content': 'Lemonade.'},
      ]) {
    gateway.handler = _answer;
  }

  final EditGateway gateway;
  final StoredTranscript stored;
  bool running = false;
  bool refusesCuts = false;

  /// Refuses a prompt, after its cut where that is an edit of its own.
  bool refusesPrompts = false;
  String _said = '';
  int _turns = 0;
  int _row = 14;

  Object? _answer(String method, Map<String, dynamic> params) {
    void cut(Object? row) {
      if (row == null) return;
      if (running || refusesCuts) {
        throw const GatewayRefusal(4009, 'session_busy', {
          'reason': 'session_busy',
        });
      }
      stored.transcript = [
        for (final it in stored.transcript)
          if ((it['id']! as int) < (row as int)) it,
      ];
    }

    switch (method) {
      case 'session.resume':
        return {
          'session_id': 'rt-1',
          'stored_session_id': 'stored-1',
          'running': running,
          if (gateway.authority) ...{
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
          },
        };
      case 'session.mutate':
        cut((params['payload'] as Map)['target_message_id']);
        return null;
      case 'prompt.submit':
        if (refusesPrompts) throw const GatewayRefusal(4001, 'refused');
        cut(params['truncate_before_row_id']);
        running = true;
        _said = '';
        _turns++;
        stored.transcript = [
          ...stored.transcript,
          {'id': ++_row, 'role': 'user', 'content': params['text']},
        ];
        return gateway.authority
            ? {'admission_id': 'adm-$_turns'}
            : {'status': 'streaming'};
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
        if (gateway.authority) 'admission_id': 'adm-$_turns',
      },
    }),
  );

  void says(String words) {
    if (_said.isEmpty) _tell('message.start', {});
    _said += words;
    _tell('message.delta', {'text': words});
  }

  void unwinds() => ends(status: 'interrupted');

  void ends({String? status}) {
    stored.transcript = [
      ...stored.transcript,
      {'id': ++_row, 'role': 'assistant', 'content': _said},
    ];
    running = false;
    _tell('message.complete', {'text': _said, 'status': ?status});
    _tell('session.info', {'running': false});
  }

  bool get wasStopped =>
      gateway.methods.any((it) => it == 'session.interrupt' || it == 'prompt.cancel');

  Iterable<Object?> get rows => stored.transcript.map((row) => row['content']);
}

/// Hermes's API server, which makes a session for an edit.
class _ApiServer extends HermesApiService {
  _ApiServer()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          apiKey: 'key',
        ),
      );

  /// What it was asked, and what was stopped.
  final log = <String>[];
  var turn = StreamController<HermesRunEvent>();
  var _sessions = 0;
  bool refuses = false;

  @override
  Future<String> createSession({
    String? title,
    CancelToken? cancelToken,
  }) async => 'made-${++_sessions}';

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async {
    if (refuses) {
      throw DioException.badResponse(
        statusCode: 400,
        requestOptions: RequestOptions(),
        response: Response(requestOptions: RequestOptions(), statusCode: 400),
      );
    }
    log.add('$input in $sessionId');
    turn = StreamController<HermesRunEvent>();
    return 'run-$_sessions';
  }

  @override
  Stream<HermesRunEvent> runEvents(
    String runId, {
    String? sessionId,
    CancelToken? cancelToken,
    int? lastEventId,
    void Function(int seq)? onSequence,
  }) => turn.stream;

  @override
  Future<void> deleteSession(String id, {CancelToken? cancelToken}) async =>
      log.add('$id deleted');

  @override
  Future<void> stopRun(String runId, {CancelToken? cancelToken}) async =>
      log.add('$runId stopped');
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _Config extends HermesConfigController {
  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
    desktopAuthKind: HermesDesktopAuthKind.legacyToken,
    desktopCredentials: HermesDesktopCredentials(legacyToken: 'session-token'),
  );
}

final _model = hermesDesktopModel(
  modelId: 'tides',
  name: 'Tides',
  provider: 'synthetic-provider',
);

class _Models extends Models {
  @override
  Future<List<Model>> build() async => [_model, hermesSyntheticModel()];
}

class _Selected extends SelectedModel {
  @override
  Model build() => _model;
}

class _ApiConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    apiKey: 'key',
  );

  @override
  Future<String> ensureSessionKey() async => 'memory';

  @override
  String documentTrustPrincipalId() => 'principal';
}

class _SelectedAgent extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

class _Open extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

/// A Hermes chat of two questions with their answers.
class _Chat {
  _Chat({required bool authority, this.api})
    : hermes = _Hermes(authority: authority);

  final _Hermes hermes;

  /// In place of the gateway.
  final _ApiServer? api;
  late final app = ProviderContainer(
    overrides: [
      openWebUiDatabaseAccessProvider.overrideWith(_Open.new),
      appDatabaseProvider.overrideWith((ref) {
        final database = AppDatabase(NativeDatabase.memory());
        ref.onDispose(() => unawaited(database.close()));
        return database;
      }),
      directLocalDatabaseProvider.overrideWith((ref) {
        final database = AppDatabase(NativeDatabase.memory());
        ref.onDispose(() => unawaited(database.close()));
        return database;
      }),
      hermesDraftOwnerProvider.overrideWithValue('pier'),
      apiServiceProvider.overrideWithValue(null),
      socketServiceProvider.overrideWithValue(null),
      reviewerModeProvider.overrideWithValue(false),
      hermesConfigProvider.overrideWith(
        api == null ? _Config.new : _ApiConfig.new,
      ),
      hermesApiServiceProvider.overrideWithValue(
        api ?? desktopGatewayService(hermes.gateway, hermes.stored),
      ),
      if (api != null)
        hermesCapabilitiesProvider.overrideWith(
          (_) async => const HermesCapabilities(),
        ),
      modelsProvider.overrideWith(_Models.new),
      selectedModelProvider.overrideWith(
        api == null ? _Selected.new : _SelectedAgent.new,
      ),
      activeConversationProvider.overrideWith(_Active.new),
    ],
  );

  int taken = 0;

  static Future<_Chat> opened({
    bool authority = false,
    _ApiServer? api,
  }) async {
    final chat = _Chat(authority: authority, api: api);
    addTearDown(chat.app.dispose);
    chat.app.read(hermesConfigProvider);
    await chat.app.read(modelsProvider.future);
    chat.app.listen(chatMessagesProvider, (_, _) {});
    chat.app
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: 'local:hermes_stored-1',
              title: 'Synthetic picnic',
              createdAt: DateTime(2026, 11, 7),
              updatedAt: DateTime(2026, 11, 7),
              metadata: const {
                'backend': 'hermes',
                'hermesSessionId': 'stored-1',
              },
              messages: [
                for (final (id, words) in [
                  ('u1', 'Snacks?'),
                  ('a1', 'Rolls.'),
                  ('u2', 'Drinks?'),
                  ('a2', 'Lemonade.'),
                ])
                  ChatMessage(
                    id: id,
                    role: id.startsWith('u') ? 'user' : 'assistant',
                    content: words,
                    timestamp: DateTime(2026, 11, 7),
                  ),
              ],
            ),
          ),
        );
    await pumpEventQueue();
    return chat;
  }

  /// "Drinks?" edited to "Cake?", whose answer is being written.
  static Future<_Chat> answering({
    bool authority = false,
    _ApiServer? api,
  }) async {
    final chat = await opened(authority: authority, api: api);
    chat.edit('Cake?').ignore();
    await pumpEventQueue();
    api == null
        ? chat.hermes.says('Half a cake')
        : api.turn.add(const HermesTokenDelta('Half a cake'));
    await pumpEventQueue();
    chat.taken = 0;
    return chat;
  }

  Future<bool> edit(String words) => resendEditedUserMessage(
    app,
    messageId: 'u2',
    newText: words,
    onTaken: () => taken++,
  );

  /// What the chat shows, an answer on its way with `…`, a failed one with `!`.
  List<String> page() => [
    for (final message in app.read(chatMessagesProvider))
      '${message.content}${message.isStreaming ? '…' : ''}'
          '${message.error == null ? '' : '!'}',
  ];
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final authority in [false, true]) {
    group('a question edited while it is answered, over '
        '${authority ? 'a session authority' : 'the legacy wire'},', () {
      const edited = ['Snacks?', 'Rolls.', 'Ice?', '…'];
      const before = ['Snacks?', 'Rolls.', 'Cake?', 'Half a cake'];

      test('goes once Hermes ended that answer, and stands above the new one '
          'alone', () async {
        final chat = await _Chat.answering(authority: authority);
        final hermes = chat.hermes;
        final seen = <String>{};
        chat.app.listen(
          chatMessagesProvider,
          (_, _) => seen.addAll(chat.page().take(2)),
        );
        final sent = chat.edit('Ice?');
        await pumpEventQueue();
        check(chat.page()).deepEquals(edited);
        check(hermes.wasStopped).isTrue();
        // What it still says goes nowhere.
        hermes.says(' and more');
        await pumpEventQueue();
        check(chat.page()).deepEquals(edited);
        check(hermes.gateway.calls('prompt.submit')).length.equals(1);
        check(chat.taken).equals(0);

        hermes.unwinds();
        await pumpEventQueue();
        check(hermes.rows).deepEquals(['Snacks?', 'Rolls.', 'Ice?']);
        check(chat.taken).equals(1);
        check(chat.page()).deepEquals(edited);

        hermes
          ..says('Cold ice')
          ..ends();
        await pumpEventQueue();
        check(await sent).isTrue();
        check(chat.page()).deepEquals([...edited.take(3), 'Cold ice']);
        // The answer above was never written into.
        check(seen).deepEquals({'Snacks?', 'Rolls.'});
      });

      test('comes back where Hermes takes no cut then', () async {
        final chat = await _Chat.answering(authority: authority);
        final sent = chat.edit('Ice?');
        final refused = check(sent).throws<HermesEditRefused>(
          (it) => it.has((it) => it.error, 'error').isNotNull(),
        );
        await pumpEventQueue();
        chat.hermes
          ..refusesCuts = true
          ..unwinds();
        await refused;
        check(chat.page()).deepEquals(before);
        check(chat.taken).equals(0);
        check(chat.hermes.rows).deepEquals([...before.take(3), 'Half a cake']);
      });

      test('comes back where Hermes does not end that answer', () {
        fakeAsync((time) {
          late _Chat chat;
          _Chat.answering(authority: authority).then((it) => chat = it);
          time.flushMicrotasks();
          time.elapse(const Duration(seconds: 1));
          Object? refused;
          chat
              .edit('Ice?')
              .then<void>((_) {}, onError: (Object e) => refused = e);
          time.elapse(const Duration(seconds: 9));
          check(chat.page()).deepEquals(edited);
          check(refused).isNull();
          time.elapse(const Duration(seconds: 2));
          check(refused).isA<HermesEditRefused>();
          check(chat.page()).deepEquals(before);
          check(chat.taken).equals(0);
          check(chat.hermes.gateway.calls('prompt.submit')).length.equals(1);

          // Its words are kept until it is saved once more, or given up.
          SentMessage? kept() => chat.app.read(sentMessagesProvider).of('u2');
          check(kept()).isNotNull();
          giveUpRefusedEdit(chat.app, 'u2');
          check(kept()).isNull();
        });
      });

      for (final leaves in [false, true]) {
        test('is over where ${leaves ? 'the chat is left' : 'Stop is pressed'}, '
            'though Hermes does not end that answer', () {
          fakeAsync((time) {
            late _Chat chat;
            _Chat.answering(authority: authority).then((it) => chat = it);
            time.elapse(const Duration(seconds: 1));
            Object? refused;
            var over = false;
            chat
                .edit('Ice?')
                .then<void>((_) {}, onError: (Object e) => refused = e)
                .whenComplete(() => over = true);
            time.elapse(const Duration(seconds: 1));
            if (leaves) {
              chat.app.read(activeConversationProvider.notifier).set(null);
            } else {
              chat.app.read(stopGenerationSettledProvider)().ignore();
            }
            time.elapse(const Duration(seconds: 12));
            check(over).isTrue();
            check(refused).isNull();
            if (!leaves) {
              check(chat.page()).deepEquals([...edited.take(3), '']);
            }
          });
        });

        test('is not sent where ${leaves ? 'the chat is left' : 'Stop is pressed'} '
            'before that', () async {
          final chat = await _Chat.answering(authority: authority);
          final sent = chat.edit('Ice?');
          await pumpEventQueue();
          if (leaves) {
            chat.app.read(activeConversationProvider.notifier).set(null);
          } else {
            await chat.app.read(stopGenerationSettledProvider)();
          }
          chat.hermes.unwinds();
          await sent;
          await pumpEventQueue();
          check(chat.hermes.gateway.calls('prompt.submit')).length.equals(1);
          check(chat.hermes.rows).deepEquals([...before.take(3), 'Half a cake']);
          if (!leaves) {
            check(chat.page()).deepEquals([...edited.take(3), '']);
          }
        });
      }
    });
  }

  // The session is cut before the prompt goes out: the old rows are gone there.
  test('an edit that Hermes refuses after its cut stands in the chat, and goes '
      'out from there', () async {
    final chat = await _Chat.opened(authority: true);
    chat.hermes.refusesPrompts = true;
    check(await chat.edit('Ice?')).isTrue();
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', '!']);
    check(chat.hermes.rows).deepEquals(['Snacks?', 'Rolls.']);
    check(chat.taken).equals(1);

    chat.hermes.refusesPrompts = false;
    final again = regenerateHistoricalMessageById(
      chat.app,
      chat.app.read(chatMessagesProvider).last.id,
    );
    await pumpEventQueue();
    chat.hermes
      ..says('Cold ice')
      ..ends();
    await again;
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold ice']);
    check(chat.hermes.rows)
        .deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold ice']);
  });

  test('an edit that the API server refuses comes back, in the session it was in',
      () async {
    final api = _ApiServer()..refuses = true;
    final chat = await _Chat.opened(api: api);
    final before = chat.app.read(chatMessagesProvider);
    await check(chat.edit('Ice?')).throws<HermesEditRefused>();
    check(chat.app.read(chatMessagesProvider)).deepEquals(before);
    final open = chat.app.read(activeConversationProvider)!;
    check(open.id).equals('local:hermes_stored-1');
    check(open.metadata['hermesSessionId']).equals('stored-1');
    check(open.messages).deepEquals(before);
    check(chat.app.read(hermesActiveSessionProvider)).equals('stored-1');
    // The one made for it holds nothing.
    check(api.log).deepEquals(['made-1 deleted']);

    // It is still one of Hermes's own: saved once more, the edit goes to a session
    // made for it again.
    check(isNativeHermesConversation(open)).isTrue();
    api
      ..refuses = false
      ..log.clear();
    chat.edit('Ice?').ignore();
    await pumpEventQueue();
    check(api.log).deepEquals(['Ice? in made-2']);
  });

  test('a question edited while it is answered, over the API server, stops that '
      'answer and stands above the new one alone', () async {
    final api = _ApiServer();
    final chat = await _Chat.answering(api: api);
    check(api.log).deepEquals(['Cake? in made-1']);
    final before = api.turn;
    final sent = chat.edit('Ice?');
    await pumpEventQueue();
    before.add(const HermesTokenDelta(' and more'));
    await pumpEventQueue();
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', '…']);
    check(chat.taken).equals(1);
    api.turn
      ..add(const HermesTokenDelta('Cold ice'))
      ..add(const HermesRunDone());
    await sent;
    check(chat.page()).deepEquals(['Snacks?', 'Rolls.', 'Ice?', 'Cold ice']);
    check(api.log).deepEquals([
      'Cake? in made-1',
      'run-1 stopped',
      'Ice? in made-2',
    ]);
  });
}
